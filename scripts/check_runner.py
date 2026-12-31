#!/usr/bin/env python3
"""Shared check runner: concurrent mise tasks, reuse of passes, one compile per test binary.

  check_runner.py run [TASK...] [--all] [--force] [--affected] [--jobs N]
  check_runner.py inputs TASK

Check scripts import the helper part: odin_binary, run_tests, parallel, exclusive.
Standard library only. Repository facts belong in check-runner.toml, never here.
"""

import argparse
import contextlib
import fcntl
import hashlib
import json
import os
import platform
import queue
import re
import select
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
from pathlib import Path
from typing import NamedTuple

SELF = Path(__file__).resolve()
ROOT = SELF.parents[1]
CONFIG_FILE = "check-runner.toml"
STATUSES = ("passed", "failed", "timed out", "stopped")
TOKEN = "CHECK_RUN_TOKEN"
POLL = 0.05
# The same switch in every repository that uses this file: "1" also compiles optimized builds.
RELEASE = "ODIN_CHECK_RELEASE"
CONTROLS = "ODIN_CHECK_CONTROLS"


class ConfigError(Exception):
    pass


class CompileError(Exception):
    pass


class SelectionError(Exception):
    pass


def sha(data):
    return hashlib.sha256(data).hexdigest()


def file_sha(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def build_root():
    path = Path(os.environ.get("ODIN_BUILD_ROOT") or Path.home() / ".builds" / "odin").expanduser()
    path.mkdir(parents=True, exist_ok=True)
    return path.resolve()


def shared_dir(*parts):
    path = build_root().joinpath("check-runner", *parts)
    path.mkdir(parents=True, exist_ok=True)
    return path


def write_atomic(path, text):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".tmp-")
    with os.fdopen(fd, "w") as f:
        f.write(text)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


# ---------------------------------------------------------------- config

TOP_KEYS = {"project", "suite", "extra", "producers", "tools", "containers", "timeout_minutes", "store_gib", "tasks", "task_limit_seconds"}
TASK_KEYS = {"exclusive", "reads", "ignore", "after", "timeout_minutes", "pass_env", "slow_reason"}
MISE_KEYS = {"run", "env", "shell", "depends", "wait_for", "description", "sources", "outputs", "alias", "quiet",
             "hide"}


def load_config(root=ROOT):
    path = root / CONFIG_FILE
    try:
        data = tomllib.loads(path.read_text()) if path.exists() else {}
    except (OSError, tomllib.TOMLDecodeError) as e:
        raise ConfigError(f"{CONFIG_FILE}: {e}")
    bad = set(data) - TOP_KEYS
    if bad:
        raise ConfigError(f"{CONFIG_FILE}: unknown keys {sorted(bad)}")
    config = {"project": root.name, "suite": "test", "extra": [], "producers": [], "tools": [], "containers": [],
              "timeout_minutes": 90, "store_gib": 6, "tasks": {}} | data
    if "task_limit_seconds" in config:
        limit = config["task_limit_seconds"]
        if type(limit) is not int or limit < 1:
            raise ConfigError(f"{CONFIG_FILE}: task_limit_seconds must be a positive integer")
    tools = config["tools"]
    if not isinstance(tools, list) or any(
        not isinstance(name, str) or not name or Path(name).is_absolute()
        or any(part in ("", ".", "..") for part in name.split("/")) for name in tools
    ):
        raise ConfigError(f"{CONFIG_FILE}: tools must be checkout-relative directories")
    for name, entry in config["tasks"].items():
        if "slow_reason" in entry:
            reason = entry["slow_reason"]
            if not isinstance(reason, str) or not reason.strip():
                raise ConfigError(f"{CONFIG_FILE}: task {name}: slow_reason must be non-empty text")
        bad = set(entry) - TASK_KEYS
        if bad:
            raise ConfigError(f"{CONFIG_FILE}: task {name}: unknown keys {sorted(bad)}")
    return config


def load_mise(root=ROOT):
    try:
        return tomllib.loads((root / "mise.toml").read_text())
    except (OSError, tomllib.TOMLDecodeError) as e:
        raise ConfigError(f"mise.toml: {e}")


class Task(NamedTuple):
    name: str
    run: list
    env: dict
    shell: list
    depends: list
    wait_for: list


def as_list(value):
    return [value] if isinstance(value, str) else list(value or [])


def read_task(mise, name):
    """One mise task as the runner executes it. Anything unsupported is an error, never a guess."""
    raw = mise.get("tasks", {}).get(name)
    if raw is None:
        raise ConfigError(f"unknown task {name!r}")
    bad = set(raw) - MISE_KEYS
    if bad:
        raise ConfigError(f"task {name}: unsupported mise keys {sorted(bad)}")
    lists = {}
    for key in ("run", "depends", "wait_for"):
        lists[key] = as_list(raw.get(key))
        if not all(isinstance(entry, str) and "{{" not in entry for entry in lists[key]):
            raise ConfigError(f"task {name}: {key} has a template or a non-string entry")
    env = raw.get("env", {})
    if not all(isinstance(v, str) and "{{" not in v for v in env.values()):
        raise ConfigError(f"task {name}: env values must be plain strings")
    shell = shlex.split(raw.get("shell", "sh -c -e"))
    return Task(name, lists["run"], dict(env), shell, lists["depends"], lists["wait_for"])


# ---------------------------------------------------------------- inputs

def git(root, *args):
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0")
    done = subprocess.run(["git", "-C", str(root), *args], capture_output=True, env=env)
    if done.returncode:
        raise ConfigError(f"git {' '.join(args)}: {done.stderr.decode(errors='replace').strip()}")
    return done.stdout.decode("utf-8", "surrogateescape")


class Tree:
    """The non-ignored files of the checkout at one moment."""

    def __init__(self, root=ROOT):
        self.root = root
        self.files, self.links = set(), {}
        for name in git(root, "ls-files", "-z", "-co", "--exclude-standard").split("\0"):
            if name:
                self.add(name)
        self.dirs, self.all_dirs, self.children = {}, set(), {}
        for name in self.files:
            parts = name.split("/")
            parent = "/".join(parts[:-1])
            self.dirs.setdefault(parent, []).append(name)
            for i in range(len(parts)):
                above = "/".join(parts[:i])
                self.children.setdefault(above, set()).add(parts[i])
                if above:
                    self.all_dirs.add(above)
        modules = root / ".gitmodules"
        self.submodules = (re.findall(r"^\s*path\s*=\s*(.+?)\s*$", modules.read_text(), re.M)
                           if modules.exists() else [])

    def add(self, name):
        try:
            info = os.lstat(self.root / name)
        except OSError:
            return
        if stat.S_ISLNK(info.st_mode):
            self.links[name] = os.readlink(self.root / name)
            self.files.add(name)
        elif stat.S_ISREG(info.st_mode):
            self.files.add(name)

    def under(self, directory):
        prefix = directory + "/"
        return [f for f in self.files if f.startswith(prefix)]


def normalize(base, text):
    parts = []
    for piece in (base.split("/") if base else []) + text.split("/"):
        if piece in ("", "."):
            continue
        if piece == "..":
            if not parts:
                return None
            parts.pop()
        else:
            parts.append(piece)
    return "/".join(parts)


ODIN_IMPORT = re.compile(r'^[ \t]*(?:@\([^)]*\)[ \t]*)?(?:foreign[ \t]+)?import[ \t]+(?:\w+[ \t]+)?"([^"]+)"', re.M)
ODIN_FOREIGN = re.compile(r'^[ \t]*foreign[ \t]+import[ \t]+\w+[ \t]*\{([^}]*)\}', re.M)
ODIN_LOAD = re.compile(r'#(?:load|load_directory|load_hash)\(\s*"([^"]+)"')
ODIN_LOAD_DYNAMIC = re.compile(r'#(?:load|load_directory|load_hash)\(\s*[^"\s)]')
KNOWN_COLLECTIONS = ("core", "base", "vendor", "system")
# A git call in shell text: any global options, the subcommand and the word after it.
GIT_SHELL = re.compile(r"\bgit(?:[ \t]+(?:-[Cc][ \t]+\S+|-\S+))*[ \t]+([a-z][\w-]*)(?:[ \t]+([\w-]+))?")
# A sibling repository is outside the checkout, where no Git state is an input.
GIT_SIBLING = re.compile(r'''-C[ \t]+["']?\.\./(?!\.\.)''')
# These need only declared files and the Git state that task_inputs adds to the key.
GIT_STATE = ("show", "cat-file", "submodule")


class Scan:
    """Derive the files a task can depend on. The result is enforced by the sandbox."""

    def __init__(self, tree, containers=(), ignore=()):
        self.tree, self.containers, self.ignore = tree, set(containers), set(ignore)
        self.files, self.whole, self.git_used = set(), [], False
        self.done, self.queue, self.literal_dirs, self.words = set(), [], set(), set()
        self.collections, self.pending = {}, []

    def file(self, name, follow=True):
        if name in self.tree.files:
            self.files.add(name)
            if follow and name not in self.done:
                self.done.add(name)
                self.queue.append(name)

    def package(self, directory):
        for name in self.tree.dirs.get(directory, []):
            self.file(name, name.endswith((".odin", ".lean", ".qnt")))

    def subtree(self, directory):
        self.literal_dirs.add(directory)
        for name in self.tree.under(directory):
            self.file(name, name.endswith((".odin", ".lean", ".qnt")))

    def literal(self, base, word):
        word = word.strip().rstrip("/")
        if word in ("", ".", "..") or word in self.ignore or word.startswith(("/", "-")):
            return
        for start in {"", base}:
            name = normalize(start, word)
            if not name:
                continue
            if name in self.tree.files:
                self.file(name)
            elif name in self.tree.all_dirs:
                if name in self.containers:
                    self.literal_dirs.add(name)
                else:
                    self.subtree(name)

    def text(self, base, text, shell=False):
        for match in re.finditer(r"-collection:(\w+)=([\w./-]+)", text):
            self.collections[match[1]] = normalize("", match[2]) or ""
        quoted = set(re.findall(r'''["']([^"'\n]+)["']''', text))
        words = re.split(r'''[\s"'=;:,()]+''', text) if shell else []
        for value in quoted:
            if " " in value:
                words += value.split() if shell else []
            else:
                words += [value] + re.split(r"[=:]", value)
        for match in re.findall(r"""(?:/\s*["'][^"'\n]+["']\s*){2,}""", text):
            words.append("/".join(re.findall(r"""["']([^"'\n]+)["']""", match)))
        for word in set(words):
            self.literal(base, word)
            self.literal(base, re.sub(r"^\{\w+\}/", "", word))
        self.words.update(words)

    def commands(self, entries):
        for entry in entries:
            self.text("", entry, shell=True)
            self.shell_git(entry, "the task command")

    def shell_git(self, text, where):
        for call in GIT_SHELL.finditer(text):
            if GIT_SIBLING.search(call[0]):
                continue
            sub, after = call[1], call[2]
            self.git_used |= sub in GIT_STATE
            if sub not in ("config", "show", "cat-file") and (sub, after) != ("submodule", "status"):
                self.unbounded(f"git subcommand in {where}", git_used=True)

    def unbounded(self, why, git_used=False):
        if why not in self.whole:
            self.whole.append(why)
        self.git_used |= git_used

    def odin(self, name, base, text):
        specs = ODIN_IMPORT.findall(text)
        for group in ODIN_FOREIGN.findall(text):
            specs += re.findall(r'"([^"]+)"', group)
        for spec in specs:
            if ":" in spec:
                collection, _, rest = spec.partition(":")
                if collection not in KNOWN_COLLECTIONS:
                    self.pending.append((name, collection, rest))
                continue
            target = normalize(base, spec)
            if target in self.tree.files:
                self.file(target)
            elif target in self.tree.all_dirs:
                self.package(target)
        for load in ODIN_LOAD.findall(text):
            target = normalize(base, load) or ""
            self.file(target)
            if target in self.tree.all_dirs:
                self.package(target)
        if ODIN_LOAD_DYNAMIC.search(text):
            self.unbounded(f"#load of a computed name in {name}")

    def python(self, name, base, text):
        if base and base not in self.containers:
            self.subtree(base)
        self.text(base, text)
        for module in re.findall(r"^\s*(?:from|import)\s+([\w.]+)", text, re.M):
            for start in (base, "scripts", ""):
                self.file(normalize(start, module.replace(".", "/") + ".py") or "")
        for directory in list(self.literal_dirs):
            for word in list(self.words):
                if word and "/" not in word and f"{directory}/{word}" in self.tree.all_dirs:
                    for inner in self.tree.under(f"{directory}/{word}"):
                        self.file(inner)
        self.git_used |= bool(re.search(r'''["']git["'],\s*["'](?:show|cat-file|submodule)["']''', text)
                              or re.search(r"\bgit\s+(?:show|cat-file|submodule)\b", text))
        # Anything else after "git", including a variable or *args, is unknown.
        if re.search(r'''["']git["'],\s*(?!["'](?:config|show|cat-file|submodule)["'])[^\s\])]''', text):
            self.unbounded(f"git subcommand in {name}", git_used=True)

    def run(self):
        while self.queue or self.pending:
            while self.queue:
                name = self.queue.pop()
                # The runner is keyed by its own digest; its strings are not task inputs.
                if name in self.tree.links or self.tree.root / name == SELF:
                    continue
                base = name.rpartition("/")[0]
                if not name.endswith((".py", ".sh", ".odin", ".lean", ".qnt")):
                    continue
                text = (self.tree.root / name).read_text(errors="replace")
                if name.endswith(".py"):
                    self.python(name, base, text)
                elif name.endswith(".sh"):
                    if base and base not in self.containers:
                        self.subtree(base)
                    self.text(base, text, shell=True)
                    self.shell_git(re.sub(r"(?m)^\s*#.*", "", text), name)
                elif name.endswith(".odin"):
                    self.odin(name, base, text)
                elif name.endswith(".lean"):
                    for module in re.findall(r"^import\s+([\w.]+)", text, re.M):
                        self.file(module.replace(".", "/") + ".lean")
                        self.file(f"{base}/{module.replace('.', '/')}.lean")
                else:
                    for module in re.findall(r'from\s+"([^"]+)"', text):
                        self.file(normalize(base, module + ".qnt") or "")
            pending, self.pending = self.pending, []
            for name, collection, rest in pending:
                if collection == "raven" and collection not in self.collections:
                    continue  # Submodules are always inputs.
                if collection not in self.collections:
                    self.unbounded(f"unknown Odin collection {collection!r} in {name}")
                    continue
                target = normalize(self.collections[collection], rest)
                if target in self.tree.all_dirs:
                    self.package(target)
        return self


def scan_task(tree, config, task):
    entry = config["tasks"].get(task.name, {})
    scan = Scan(tree, config["containers"], entry.get("ignore", ()))
    scan.commands(task.run)
    for word in as_list(entry.get("reads")):
        if word == ".":
            scan.unbounded("reads = [\".\"]")
        elif word.rstrip("/") in tree.all_dirs:
            scan.subtree(word.rstrip("/"))
        elif word in tree.files:
            scan.file(word)
        else:
            # An ignored or out of tree file kept on purpose.
            path = tree.root / word
            if path.is_dir():
                for current, _, names in os.walk(path):
                    scan.files.update(os.path.relpath(os.path.join(current, n), tree.root) for n in names)
            elif path.is_file():
                scan.files.add(word)
    scan.run()
    return scan


class Digests:
    def __init__(self):
        self.cache = {}

    def of(self, path):
        info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode):
            return "link:" + os.readlink(path)
        key = (str(path), info.st_size, info.st_ino, info.st_ctime_ns)
        if key not in self.cache:
            self.cache[key] = f"{int(bool(info.st_mode & 0o111))}:{file_sha(path)}"
        return self.cache[key]


def submodule_state(path, digests):
    """Checked-out revision and every local change, recursively."""
    if not (path / ".git").exists():
        return "absent"
    state = {"head": git(path, "rev-parse", "HEAD").strip(), "changes": {}}
    entries = git(path, "status", "--porcelain", "-z", "--untracked-files=all", "--ignore-submodules=all",
                  "--no-renames").split("\0")
    for entry in filter(None, entries):
        name = entry[3:]
        target = path / name
        state["changes"][name] = entry[:2] + (digests.of(target) if target.is_symlink() or target.is_file()
                                              else "")
    modules = path / ".gitmodules"
    if modules.exists():
        for inner in re.findall(r"^\s*path\s*=\s*(.+?)\s*$", modules.read_text(), re.M):
            state[inner] = submodule_state(path / inner, digests)
    return state


# ---------------------------------------------------------------- environment

def mise_tools(root, env):
    """Versions, install paths and PATH entries of the tools named by this mise.toml."""
    mise = shutil.which("mise", path=env.get("PATH"))
    if not mise:
        raise ConfigError("mise is not on PATH")

    def call(*args):
        done = subprocess.run([mise, *args], cwd=root, capture_output=True, text=True, env=env)
        if done.returncode:
            raise ConfigError(f"mise {' '.join(args)}: {done.stderr.strip()}")
        return done.stdout

    ours = os.path.realpath(root / "mise.toml")
    tools = {}
    for name, entries in json.loads(call("ls", "--current", "--json")).items():
        for entry in entries:
            if os.path.realpath(entry.get("source", {}).get("path", "")) == ours:
                tools[name] = f"{entry.get('version')} {entry.get('install_path')}"
    installs = [t.split(" ", 1)[1] for t in tools.values()]
    paths = [p for p in call("bin-paths").splitlines()
             if any(p == i or p.startswith(i + "/") for i in installs)]
    return tools, paths + [os.path.dirname(mise)]


def os_items():
    def out(*argv):
        try:
            return subprocess.run(argv, capture_output=True, text=True, timeout=60).stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            return "unknown"
    return {"build": out("sw_vers", "-buildVersion"), "sdk": out("xcrun", "--show-sdk-version"),
            "xcode": out("xcode-select", "-p"), "cpu": platform.machine()}


class Context:
    """Facts shared by every task key of one run."""

    def __init__(self, root=ROOT):
        self.root = root
        self.config = load_config(root)
        self.mise = load_mise(root)
        caller = os.environ
        self.base_env = {k: v for k, v in caller.items()
                         if k in ("HOME", "USER", "LOGNAME", "LANG", "ODIN_BUILD_ROOT", "RAVEN_BUILD_ROOT",
                                  "MISE_TRUSTED_CONFIG_PATHS")
                         or k.startswith("LC_") or (k.startswith("MISE_") and k.endswith("_DIR"))}
        self.base_env["TERM"] = "dumb"
        release = caller.get(RELEASE, "")
        if release not in ("", "1"):
            raise ConfigError(f"{RELEASE} must be 1, empty or unset, not {release!r}")
        controls = caller.get(CONTROLS, "")
        if controls not in ("", "1"):
            raise ConfigError(f"{CONTROLS} must be 1, empty or unset, not {controls!r}")
        if release:
            self.base_env[RELEASE] = release
        elif controls:
            self.base_env[CONTROLS] = controls
        tools, paths = mise_tools(root, dict(self.base_env, PATH=caller.get("PATH", "")))
        self.tools = tools
        system = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        extra = []
        for key, value in self.mise.get("env", {}).items():
            if key == "_" and isinstance(value, dict) and set(value) <= {"path"}:
                extra = [str(root / p) for p in as_list(value.get("path"))]
            elif isinstance(value, str) and "{{" not in value:
                self.base_env[key] = value
            else:
                raise ConfigError(f"mise.toml: unsupported [env] entry {key!r}")
        self.base_env["PATH"] = os.pathsep.join(dict.fromkeys(extra + paths + system))
        odin = shutil.which("odin", path=self.base_env["PATH"])
        self.tool_items = {f"tool:{name}": value for name, value in tools.items()}
        if odin:
            self.tool_items["tool:odin-executable"] = file_sha(os.path.realpath(odin))
        self.os = canonical(os_items())
        self.runner = file_sha(SELF)
        self.sandbox = subprocess.run(["sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true"],
                                      capture_output=True).returncode == 0 if shutil.which("sandbox-exec") else False

    def task_env(self, task):
        env = dict(self.base_env)
        for name in self.config["tasks"].get(task.name, {}).get("pass_env", []):
            if name in os.environ:
                env[name] = os.environ[name]
        env.update(task.env)
        return env


# ---------------------------------------------------------------- key, records, sandbox

class Inputs(NamedTuple):
    items: dict
    files: list
    whole: list
    stamps: dict


def task_inputs(ctx, tree, digests, task, producers):
    """The key items of one task. producers maps a producer name to its key."""
    config, scan = ctx.config, scan_task(tree, ctx.config, task)
    whole = list(scan.whole)
    if not ctx.sandbox:
        whole.append("no working sandbox-exec")
    files = sorted(tree.files | scan.files if whole else scan.files)
    entry = config["tasks"].get(task.name, {})
    items = {
        "runner": ctx.runner,
        "config": canonical([entry, config["containers"], task_tools(config, task.name, producers)]),
        "task": canonical([task.run, task.env, task.shell, ctx.mise.get("tools", {}), ctx.mise.get("env", {})]),
        "os": ctx.os,
    }
    stamps = {}
    for name in files:
        path = tree.root / name
        items[f"file:{name}"] = digests.of(path)
        info = os.lstat(path)
        stamps[name] = (info.st_size, info.st_ino, info.st_ctime_ns)
    if not whole:
        for directory in listable(tree, scan.files)[1] | {""}:
            if not set(tree.dirs.get(directory, [])) <= scan.files or directory == "":
                items[f"names:{directory or '.'}"] = canonical(sorted(tree.children.get(directory, ())))
    for name in tree.submodules:
        items[f"submodule:{name}"] = canonical(submodule_state(tree.root / name, digests))
    for name, value in ctx.task_env(task).items():
        if name not in ("HOME", "USER", "LOGNAME", "MISE_TRUSTED_CONFIG_PATHS"):
            items[f"env:{name}"] = value
    items.update(ctx.tool_items)
    for name, key in producers.items():
        items[f"producer:{name}"] = key
    if scan.git_used:
        items["git:HEAD"] = git(tree.root, "rev-parse", "HEAD").strip()
        items["git:index"] = sha(git(tree.root, "ls-files", "-s", "-z").encode("utf-8", "surrogateescape"))
    return Inputs(items, files, whole, stamps)


def key_of(items):
    return sha(canonical(items).encode())


def record_dir(project, task):
    return shared_dir("passes", project, task.replace(":", "="))


def read_record(path, task):
    """A record, or None for anything missing, damaged or unfamiliar."""
    try:
        first, second, rest = Path(path).read_text().split("\n", 2)
        if rest or sha(first.encode()) != second:
            return None
        record = json.loads(first)
        key = Path(path).stem
        if record["schema"] != 1 or record["task"] != task or record["key"] != key \
                or key_of(record["items"]) != key:
            return None
        return record
    except (OSError, ValueError, KeyError, TypeError):
        return None


def write_record(project, task, key, record):
    line = canonical(record)
    write_atomic(record_dir(project, task) / f"{key}.json", f"{line}\n{sha(line.encode())}\n")


def newest_record(project, task):
    paths = sorted(record_dir(project, task).glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True)
    for path in paths:
        record = read_record(path, task)
        if record:
            return record
    return None


def listable(tree, files):
    """Directories to allow completely, and directories whose listing is allowed."""
    below = {}
    for name in tree.files:
        parts = name.split("/")
        for i in range(1, len(parts)):
            below.setdefault("/".join(parts[:i]), []).append(name)
    full = {d for d, names in below.items() if all(n in files for n in names)}
    listed = {d for d, names in tree.dirs.items() if d and d not in full and all(n in files for n in names)}
    listed |= {name.rpartition("/")[0] for name in files if name.endswith(".py") and "/" in name}
    return full, listed - full


def task_tools(config, name, producers):
    if producers or name in config["producers"]:
        return config["tools"]
    return ()


RAVEN_OUTPUT_SLOTS = (".raven", "_apalache-out")


def raven_output_paths(tree, ignored_dirs, env):
    root = tree.root

    def is_ignored_output(path):
        if path == root or not path.is_relative_to(root):
            return False
        if path.exists() and not path.is_dir():
            return False
        name = path.relative_to(root).as_posix()
        if name in tree.files or name in tree.all_dirs:
            return False
        if any(path.is_relative_to(directory) for directory in ignored_dirs):
            return True
        # An ignored directory may not have been created when the profile is made.
        return subprocess.run(["git", "-C", str(root), "check-ignore", "-q", "--", name + "/"],
                              capture_output=True).returncode == 0

    slots = [root / name for name in RAVEN_OUTPUT_SLOTS]
    targets = {slot.resolve() for slot in slots if slot.is_dir()}
    outputs = {target for target in targets if is_ignored_output(target)}
    override = env.get("RAVEN_BUILD_ROOT")
    if override and not os.path.lexists(slots[0]):
        home = env.get("HOME") or str(Path.home())
        if override == "~" or override.startswith("~/"):
            override = home + override[1:]
        try:
            parent = (root / Path(override).expanduser()).resolve()
        except (OSError, RuntimeError, ValueError):
            return outputs
        if is_ignored_output(parent):
            # Match checkout_dir in Raven's cli/build_paths.odin so siblings stay denied.
            slug = re.sub(r"[^a-zA-Z0-9_.-]+", "-", root.name)[:64].strip(".-") or "project"
            target = parent / f"{slug}-{sha(os.fsencode(root))[:16]}"
            if not target.is_symlink() and is_ignored_output(target):
                outputs.add(target)
    return outputs


def sandbox_profile(tree, files, env, tools=()):
    """Deny every read under the checkout except the derived inputs; a denied read kills."""
    root = tree.root

    def q(path):
        return '"' + str(path).replace("\\", "\\\\").replace('"', '\\"') + '"'

    files = set(files)
    full, listed = listable(tree, files)
    top = {d for d in full if d.rpartition("/")[0] not in full}
    metadata = {""}
    for name in files:
        parts = name.split("/")
        metadata.update("/".join(parts[:i]) for i in range(1, len(parts)))
    for directory in listed | full | {""}:
        path = root / directory
        if path.is_dir():
            metadata.update(os.path.relpath(c.path, root) for c in os.scandir(path)
                            if c.is_dir(follow_symlinks=False))
    ignored = git(root, "ls-files", "-z", "-o", "-i", "--exclude-standard", "--directory").split("\0")
    ignored_dirs = [root / name for name in ignored if name.endswith("/")]
    outputs = raven_output_paths(tree, ignored_dirs, env)
    literals = [""] + [n for n in (".gitmodules", "mise.toml", CONFIG_FILE)]
    # The task can publish these links after the profile has been generated.
    literals += [name for name in RAVEN_OUTPUT_SLOTS if name not in tree.all_dirs and name not in tree.files]
    literals += [c.name for c in os.scandir(root) if c.is_symlink()]
    literals += [f for f in files if not any(f.startswith(d + "/") for d in top)]
    allow = [f"(subpath {q(root / d)})" for d in sorted(top)]
    # .git is a directory in a clone and a file in a worktree; subpath matches both.
    allow += [f"(subpath {q(root / d)})" for d in (".git", *tree.submodules)]
    allow += [f"(subpath {q(root / d)})" for d in tools]
    allow += [f"(literal {q(root / d) if d else q(root)})" for d in sorted(listed)]
    allow += [f"(literal {q(root / d) if d else q(root)})" for d in sorted(set(literals))]
    lines = ["(version 1)", "(allow default)",
             f"(deny file-read* (with send-signal SIGKILL) (subpath {q(root)}))",
             "(allow file-read-metadata " + " ".join(
                 f"(literal {q(root / d) if d else q(root)})" for d in sorted(metadata)) + ")",
             "(allow file-read* " + " ".join(allow) + ")"]
    denied = []
    for name in ignored:
        clean = name.rstrip("/")
        if clean and "__pycache__" not in clean and clean not in files \
                and any(clean.startswith(d + "/") for d in top) \
                and not any(clean == d or clean.startswith(d + "/") for d in tools):
            denied.append(f"({'subpath' if name.endswith('/') else 'literal'} {q(root / clean)})")
    if denied:
        lines.append("(deny file-read* (with send-signal SIGKILL) " + " ".join(denied) + ")")
    if outputs:
        parents = {p for path in outputs for p in path.parents if p.is_relative_to(root)}
        lines.append("(allow file-read-metadata " + " ".join(f"(literal {q(p)})" for p in sorted(parents)) + ")")
        lines.append("(allow file-read* " + " ".join(f"(subpath {q(path)})" for path in sorted(outputs)) + ")")
    lines.append(f'(allow file-read* (regex #"^{re.escape(str(root))}/.*__pycache__(/.*)?$"))')
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------- locks

class Lock:
    """One flock file. Released only by closing, so an inherited copy stays held."""

    def __init__(self, name):
        self.fd = os.open(shared_dir("locks") / name, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)

    def try_lock(self, shared=False):
        try:
            fcntl.flock(self.fd, (fcntl.LOCK_SH if shared else fcntl.LOCK_EX) | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False

    def wait(self, shared=False, note=None):
        waited = False
        while not self.try_lock(shared):
            if note and not waited:
                print(note, flush=True)
            waited = True
            time.sleep(POLL * 2)
        return self

    def close(self):
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1


def try_named(name):
    lock = Lock(name)
    if lock.try_lock():
        return lock
    lock.close()
    return None


def slot_count():
    try:
        return max(1, int((shared_dir() / "slots").read_text().strip()))
    except (OSError, ValueError):
        return max(2, (os.cpu_count() or 4) // 2)


def try_slot():
    """gate, then quiet shared, then one numbered slot. Returns the held locks or None."""
    gate = try_named("gate")
    if not gate:
        return None
    quiet = Lock("quiet")
    held = quiet.try_lock(shared=True)
    gate.close()
    if held:
        for i in range(slot_count()):
            slot = try_named(f"slot.{i}")
            if slot:
                return [quiet, slot]
    quiet.close()
    return None


def close_all(locks):
    for lock in locks:
        lock.close()


# ---------------------------------------------------------------- processes

def task_processes(leader, token):
    """Processes of one task: its session, everything carrying its token, and their descendants."""
    helpers = set()

    def ps(*args):
        with subprocess.Popen(["ps", *args], stdout=subprocess.PIPE, env={"PATH": "/bin:/usr/bin"},
                              start_new_session=True) as proc:
            helpers.add(proc.pid)
            return proc.communicate()[0].decode("utf-8", "replace")

    table = ps("-axo", "pid=,ppid=,state=")
    marked = ps("-axww", "-E", "-o", "pid=,command=")
    parents = {}
    for line in table.splitlines():
        pid, ppid, state = line.split()[:3]
        if not state.startswith("Z"):
            parents[int(pid)] = int(ppid)
    found = set()
    for line in marked.splitlines():
        if token in line:
            found.add(int(line.split(None, 1)[0]))
    for pid in parents:
        try:
            if os.getsid(pid) == leader:
                found.add(pid)
        except OSError:
            pass
    roots = found | {leader}
    while True:
        more = {pid for pid, ppid in parents.items() if ppid in roots and pid not in roots}
        if not more:
            break
        roots |= more
    return (roots & set(parents)) - {os.getpid()} - helpers


def stop_processes(leader, token, include_leader=True):
    """SIGTERM, then SIGKILL until nothing is left. Returns (found, remaining)."""
    def scan():
        found = task_processes(leader, token)
        return found if include_leader else found - {leader}

    def send(pids, sig):
        for pid in pids:
            with contextlib.suppress(OSError):
                os.kill(pid, sig)

    first = left = scan()
    send(left, signal.SIGTERM)
    deadline = time.time() + 5
    while left and time.time() < deadline:
        time.sleep(0.1)
        left = scan()
    deadline = time.time() + 10
    while left and time.time() < deadline:
        send(left, signal.SIGKILL)
        time.sleep(0.1)
        left = scan()
    return first, left


def read_result(path):
    """The supervisor's result. Anything else means the task was stopped, never passed."""
    try:
        result = json.loads(Path(path).read_text())
        if result["status"] in STATUSES:
            return result
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return {"status": "stopped"}


def supervise(spec_path):
    spec = json.loads(Path(spec_path).read_text())
    asked = []
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda *_: asked.append(True))
    start, status, code = time.time(), "passed", 0
    child = None
    with open(spec["log"], "ab") as log:
        for entry in spec["run"]:
            log.write(f"$ {entry}\n".encode())
            log.flush()
            prefix = ["sandbox-exec", "-f", spec["profile"]] if spec["profile"] else []
            child = subprocess.Popen(prefix + spec["shell"] + [entry], cwd=spec["cwd"], env=spec["env"],
                                     stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                                     process_group=0)
            while child.poll() is None:
                gone = select.select([sys.stdin], [], [], POLL)[0] and not os.read(sys.stdin.fileno(), 1)
                if asked or gone:
                    status = "stopped"
                elif time.time() - start > spec["timeout"]:
                    status = "timed out"
                else:
                    continue
                break
            code = child.poll()
            if status != "passed":
                break
            if code:
                status = "failed"
                break
        found, left = stop_processes(os.getpid(), spec["env"][TOKEN], include_leader=False)
        if child is not None:
            child.poll()
        if status == "passed" and found:
            log.write(f"check runner: stopped leftover processes {sorted(found)}\n".encode())
        if left:
            log.write(f"check runner: processes still running: {sorted(left)}\n".encode())
        log.write(f"--- {status} exit={code} ---\n".encode())
    write_atomic(spec["result"], json.dumps({"status": status, "exit": code, "seconds": time.time() - start}))
    return 0


# ---------------------------------------------------------------- scheduler

class Node:
    def __init__(self, task, config):
        entry = config["tasks"].get(task.name, {})
        self.task, self.name, self.entry = task, task.name, entry
        self.exclusive = set(entry.get("exclusive", []))
        self.deps, self.order, self.producers = set(task.depends), set(), {}
        self.status, self.reason, self.record, self.run = "pending", "", None, False
        self.inputs, self.key, self.seconds, self.proc, self.locks = None, None, 0.0, None, []


DONE_OK = ("passed", "reused", "unneeded")


class Runner:
    def __init__(self, ctx, args):
        self.ctx, self.args, self.config = ctx, args, ctx.config
        self.tree, self.digests = Tree(ctx.root), Digests()
        self.nodes = {}
        self.signal, self.parent = None, os.getppid()

    # planning

    def add(self, name, trail=()):
        if name in trail:
            raise ConfigError(f"dependency cycle: {' -> '.join(trail + (name,))}")
        if name not in self.nodes:
            node = Node(read_task(self.ctx.mise, name), self.config)
            for dep in node.task.depends:
                self.add(dep, trail + (name,))
            self.nodes[name] = node  # Inserted after its dependencies: topological order.
        return self.nodes[name]

    def plan(self):
        config, mise = self.config, self.ctx.mise
        for name in [*config["tasks"], *config["producers"], *config["extra"]]:
            if name not in mise.get("tasks", {}):
                raise ConfigError(f"{CONFIG_FILE}: unknown task {name!r}")
        requested, after_suite = list(self.args.tasks), []
        if not requested:
            suite = mise.get("tasks", {}).get(config["suite"])
            if suite is None:
                raise ConfigError(f"unknown suite task {config['suite']!r}")
            requested = as_list(suite.get("depends"))
            for entry in as_list(suite.get("run")):
                match = re.fullmatch(r"mise run ([\w:.-]+)", entry)
                if not match:
                    raise ConfigError(f"suite task {config['suite']}: run entries must be 'mise run NAME'")
                after_suite.append(match[1])
            if self.args.all:
                requested += config["extra"]
        for name in requested + after_suite:
            self.add(name)
        for name in after_suite:
            self.nodes[name].order.update(n for n in requested if n != name)
        for node in self.nodes.values():
            node.order.update(n for n in [*node.task.wait_for, *node.entry.get("after", [])] if n in self.nodes)
        self.requested = set(requested + after_suite)

    def closure(self, name):
        seen, stack = set(), list(self.nodes[name].deps)
        while stack:
            dep = stack.pop()
            if dep not in seen:
                seen.add(dep)
                stack += self.nodes[dep].deps
        return seen

    def inferred(self, node):
        """Dependencies whose $out/NAME outputs this task's commands use."""
        used = set(re.findall(r"\$out/([\w.$-]+)", "\n".join(node.task.run)))
        found = []
        for dep in self.closure(node.name):
            written = set(re.findall(r'-out:["\']?\$out/([\w.$-]+)', "\n".join(self.nodes[dep].task.run)))
            if used & written:
                found.append(dep)
        return found

    def decide(self):
        config, project = self.config, self.config["project"]
        for node in self.nodes.values():
            node.pairs = self.inferred(node)
            producers = {p for p in self.closure(node.name) if p in config["producers"]} | set(node.pairs)
            node.producers = {p: self.nodes[p].key for p in sorted(producers)}
            node.inputs = task_inputs(self.ctx, self.tree, self.digests, node.task, node.producers)
            node.key = key_of(node.inputs.items)
            node.record = read_record(record_dir(project, node.name) / f"{node.key}.json", node.name)
        needed_by = {}
        for node in reversed(list(self.nodes.values())):
            wanted = needed_by.get(node.name)
            if node.name in config["producers"]:
                named = node.name in self.args.tasks
                used = [n.name for n in self.nodes.values() if n.run and node.name in self.closure(n.name)]
                node.run = bool(named or used)
                node.reason = "named" if named else (f"{used[0]} needs it" if used else "")
            elif self.args.force:
                node.run, node.reason = True, "--force"
            elif not node.record:
                node.run, node.reason = True, self.difference(node)
            elif wanted:
                node.run, node.reason = True, wanted
            for producer in node.pairs:
                if node.run:
                    used = re.search(r"\$out/[\w.$-]+", "\n".join(node.task.run))[0]
                    needed_by[producer] = f"{node.name} needs {used}"
        for node in self.nodes.values():
            if not node.run:
                node.status = "unneeded" if node.name in config["producers"] else "reused"

    def difference(self, node):
        old = newest_record(self.config["project"], node.name)
        if not old:
            return "no recorded pass"
        new, before = node.inputs.items, old["items"]
        changed = [k for k in sorted(set(new) | set(before)) if new.get(k) != before.get(k)]
        names = [k.removeprefix("file:") for k in changed]
        return ", ".join(names[:3]) + (f" and {len(names) - 3} more" if len(names) > 3 else "") + " changed"

    # running

    def priority(self):
        times = {}
        for name in self.nodes:
            try:
                times[name] = float((shared_dir("times", self.config["project"]) / name.replace(":", "=")).read_text())
            except (OSError, ValueError):
                times[name] = 1e9
        chain = {}
        for name in reversed(list(self.nodes)):
            after = [chain[n.name] for n in self.nodes.values()
                     if n.run and name in (n.deps | n.order) and n.name in chain]
            chain[name] = times[name] + max(after, default=0)
        return chain

    def interrupted(self, number, _frame):
        self.signal = number

    def execute(self):
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, self.interrupted)
        build = build_root() / f"{self.ctx.root.name}-{sha(os.fsencode(self.ctx.root))[:12]}"
        base = build / "check-runner"
        base.mkdir(parents=True, exist_ok=True)
        build.mkdir(parents=True, exist_ok=True)
        self.logs = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%d-%H%M%S-"), dir=base))
        self.tmp = build
        started, load = time.time(), os.getloadavg()
        planned = [n for n in self.nodes.values() if n.run]
        jobs = self.args.jobs or slot_count()
        print(f"plan: {len(self.nodes)} tasks, {len(planned)} to run, "
              f"{sum(n.status == 'reused' for n in self.nodes.values())} reused "
              f"(jobs {jobs}, machine slots {slot_count()})", flush=True)
        for node in self.nodes.values():
            if node.status == "reused":
                record = node.record
                print(f"reused  {node.name:28} passed {record['time']} in {record['checkout']}, "
                      f"{sum(k.startswith('file:') for k in record['items'])} files", flush=True)
        priority = self.priority()
        running, drain, told = {}, None, False
        while True:
            if os.getppid() != self.parent:
                self.signal = self.signal or signal.SIGHUP
            for name, node in list(running.items()):
                if node.proc.poll() is not None:
                    del running[name]
                    self.reap(node)
            if self.signal:
                for node in running.values():
                    node.proc.stdin.close()
                while running:
                    for name, node in list(running.items()):
                        if node.proc.poll() is not None:
                            del running[name]
                            self.reap(node)
                    time.sleep(POLL)
                break
            ready = []
            for node in self.nodes.values():
                if node.status != "pending" or node.name in running:
                    continue
                failed = [d for d in node.deps if self.nodes[d].status not in (*DONE_OK, "pending")]
                if failed:
                    node.status = "blocked"
                    print(f"blocked {node.name:28} {failed[0]} {self.nodes[failed[0]].status}", flush=True)
                elif all(self.nodes[d].status in DONE_OK for d in node.deps) \
                        and all(self.nodes[d].status != "pending" for d in node.order):
                    ready.append(node)
            if not running and not any(n.status == "pending" for n in self.nodes.values()):
                break
            ready.sort(key=lambda n: (n.name not in self.config["producers"], -priority[n.name]))
            normal = [n for n in ready if "machine" not in n.exclusive]
            machine = [n for n in ready if "machine" in n.exclusive]
            for node in normal or (machine if not running else []):
                if len(running) >= jobs:
                    break
                if any("checkout" in n.exclusive for n in running.values()) \
                        or ("checkout" in node.exclusive and running):
                    continue
                if "machine" in node.exclusive:
                    if drain is None:
                        drain = try_named("gate")
                    if drain is None:
                        break
                    quiet = Lock("quiet")
                    if not quiet.try_lock():
                        quiet.close()
                        break
                    locks, drain = [drain, quiet], None
                else:
                    locks = try_slot()
                if locks is None:
                    if not running and not told:
                        print("waiting for a machine slot", flush=True)
                        told = True
                    break
                resources = [try_named(f"res.{r}") for r in sorted(node.exclusive - {"machine", "checkout"})]
                if not all(resources):
                    close_all(locks + [r for r in resources if r])
                    continue
                node.locks = locks + resources
                self.start(node)
                running[node.name] = node
            time.sleep(POLL)
        if drain:
            drain.close()
        return self.summary(time.time() - started, load)

    def start(self, node):
        task, stem = node.task, node.name.replace(":", "=")
        run_dir = Path(tempfile.mkdtemp(prefix="run.", dir=self.tmp))
        node.run_dir = run_dir
        env = self.ctx.task_env(task)
        outer = os.environ.get(TOKEN)
        token = os.urandom(12).hex()
        env.update({"TMPDIR": str(run_dir), "TMP": str(run_dir), "TEMP": str(run_dir),
                    TOKEN: f"{outer}:{token}" if outer else token, "CHECK_UNDER_RUNNER": "1",
                    "CHECK_HELD": ",".join(sorted(node.exclusive)),
                    "CHECK_COMPILE_LOG": str(self.logs / f"{stem}.compiles")})
        node.token = token
        profile = None
        if not node.inputs.whole:
            profile = self.logs / f"{stem}.sb"
            tools = task_tools(self.config, node.name, node.producers)
            profile.write_text(sandbox_profile(self.tree, node.inputs.files, env, tools))
        node.log, node.result = self.logs / f"{stem}.log", self.logs / f"{stem}.result"
        spec = {"run": task.run, "shell": task.shell, "env": env, "cwd": str(self.ctx.root),
                "log": str(node.log), "result": str(node.result), "profile": str(profile) if profile else None,
                "timeout": 60 * node.entry.get("timeout_minutes", self.config["timeout_minutes"])}
        spec_path = self.logs / f"{stem}.spec"
        spec_path.write_text(json.dumps(spec))
        node.started = time.time()
        print(f"run     {node.name:28} {node.reason}", flush=True)
        node.proc = subprocess.Popen([sys.executable, "-B", str(SELF), "_task", str(spec_path)],
                                     stdin=subprocess.PIPE, start_new_session=True,
                                     pass_fds=[lock.fd for lock in node.locks])

    def reap(self, node):
        result = read_result(node.result)
        status = result["status"]
        note = ""
        if "seconds" not in result:
            # The supervisor died: clean up for it before any lock is released.
            _, left = stop_processes(node.proc.pid, node.token)
            note = " (supervisor died)" + (f" processes still running: {sorted(left)}" if left else "")
        if node.proc.stdin and not node.proc.stdin.closed:
            node.proc.stdin.close()
        node.seconds = result.get("seconds", time.time() - node.started)
        node.status = status
        project, stem = self.config["project"], node.name.replace(":", "=")
        if status == "passed":
            write_atomic(shared_dir("times", project) / stem, f"{node.seconds:.2f}")
            note = self.record(node)
        elif status in ("failed", "timed out"):
            (record_dir(project, node.name) / f"{node.key}.json").unlink(missing_ok=True)
        shutil.rmtree(node.run_dir, ignore_errors=True)
        close_all(node.locks)
        label = {"passed": "pass", "failed": "FAIL", "timed out": "TIMEOUT", "stopped": "stopped"}[status]
        print(f"{label:7} {node.name:28} {node.seconds:.0f} s{note}", flush=True)
        if status != "passed":
            text = node.log.read_text(errors="replace") if node.log.exists() else ""
            if status == "failed" and not node.inputs.whole \
                    and re.search(r"Killed: 9|SIGKILL|exit[ =]-?(137|9)\b", text):
                text += (f"a process was killed; it may have read a file outside the derived inputs, see "
                         f"`{SELF.name} inputs {node.name}`\n")
            sys.stdout.write(f"----- {node.name} ({node.log})\n{text}----- end of {node.name}\n")
            sys.stdout.flush()

    def record(self, node):
        """Write a pass only when the inputs are the same after the run as before it."""
        try:
            after = task_inputs(self.ctx, Tree(self.ctx.root), Digests(), node.task, node.producers)
        except (OSError, ConfigError) as e:
            return f", not recorded: {e}"
        changed = [k for k in sorted(set(after.items) | set(node.inputs.items))
                   if after.items.get(k) != node.inputs.items.get(k)]
        changed += [n for n, stamp in node.inputs.stamps.items() if after.stamps.get(n) != stamp]
        if changed:
            return f", not recorded: inputs changed ({changed[0]})"
        write_record(self.config["project"], node.name, node.key, {
            "schema": 1, "task": node.name, "key": node.key, "items": node.inputs.items,
            "seconds": round(node.seconds, 2), "time": time.strftime("%Y-%m-%d %H:%M"),
            "checkout": str(self.ctx.root), "log": str(node.log)})
        return ""

    def summary(self, wall, load):
        for node in self.nodes.values():
            if node.status == "pending":
                node.status = "stopped"
                print(f"stopped {node.name:28} not started", flush=True)
        count = {s: sum(n.status == s for n in self.nodes.values())
                 for s in ("passed", "reused", "failed", "blocked", "stopped", "timed out")}
        ran = [n for n in self.nodes.values() if n.proc]
        task_time = sum(n.seconds for n in ran)
        compiles = []
        for path in self.logs.glob("*.compiles"):
            compiles += path.read_text().split()
        print(f"ran {len(ran)}, reused {count['reused']}, failed {count['failed']}, blocked {count['blocked']}, "
              f"stopped {count['stopped']}, timed out {count['timed out']}; {wall:.0f} s wall, "
              f"{task_time:.0f} s of task time")
        explained, unexplained = over_limit({n.name: n.seconds for n in ran}, self.config)
        report_slow(self.config, explained, unexplained)
        load_after, swap = os.getloadavg(), swap_usage()
        print(f"load before {load}, after {load_after}; swap {swap}", flush=True)
        data = {"task_limit_seconds": self.config.get("task_limit_seconds"),
                "slow_tasks": [{"task": task, "seconds": seconds, "reason": reason}
                               for task, seconds, reason in [*explained, *unexplained]],
                "swap_usage": swap,
                "wall_seconds": round(wall, 1), "task_seconds": round(task_time, 1), "load_before": load,
                "load_after": load_after, "compiled": compiles.count("compiled"),
                "binaries_reused": compiles.count("reused"), "counts": count,
                "tasks": {n.name: {"status": n.status, "seconds": round(n.seconds, 1), "reason": n.reason}
                          for n in self.nodes.values()}}
        (self.logs / "summary.json").write_text(json.dumps(data, indent=1))
        print(f"log directory: {self.logs}", flush=True)
        if self.signal:
            return 128 + self.signal
        return 1 if count["failed"] + count["blocked"] + count["stopped"] + count["timed out"] else budget_exit(self.ctx.base_env, unexplained)


def over_limit(seconds, config):
    """Return the sorted task timings with and without a reason for exceeding the limit."""
    explained, unexplained = [], []
    limit = config.get("task_limit_seconds")
    if limit is None:
        return explained, unexplained
    for task, duration in sorted(seconds.items(), key=lambda item: (-item[1], item[0])):
        if duration > limit:
            reason = config.get("tasks", {}).get(task, {}).get("slow_reason")
            (explained if reason else unexplained).append((task, duration, reason))
    return explained, unexplained


def report_slow(config, explained, unexplained):
    for task, seconds, reason in [*explained, *unexplained]:
        print(f"above {config['task_limit_seconds']} s: {task} {seconds:g} s: "
              f"{reason or 'no written reason'}", flush=True)


def budget_exit(environ, unexplained):
    if unexplained and not (environ.get(RELEASE) or environ.get(CONTROLS)):
        return 1
    return 0


MISE_TIME = re.compile(r"^\[([\w:.-]+)\] Finished in (.+?)\s*$")
TIME_PART = re.compile(r"(\d+(?:\.\d+)?)(ms|h|m|s)")
TIME_UNIT = {"h": 3600, "m": 60, "s": 1, "ms": 0.001}


def log_times(lines):
    seconds = {}
    for line in lines:
        match = MISE_TIME.fullmatch(line)
        if not match:
            continue
        task, duration = match.groups()
        parts = duration.split()
        if parts and all(TIME_PART.fullmatch(part) for part in parts):
            seconds[task] = sum(float(number) * TIME_UNIT[unit]
                                for part in parts for number, unit in [TIME_PART.fullmatch(part).groups()])
    return seconds


def command_times(args):
    config = load_config()
    try:
        lines = Path(args.log).read_text(errors="replace").splitlines()
    except OSError as error:
        raise ConfigError(str(error)) from error
    seconds = log_times(lines)
    if not seconds:
        raise ConfigError("log has no task timing lines")
    explained, unexplained = over_limit(seconds, config)
    report_slow(config, explained, unexplained)
    prefixes = tuple(f"[{task}]" for task, _, _ in [*explained, *unexplained])
    for line in lines:
        if line.startswith(prefixes) and "check helper: waited " in line:
            print(line)
    return int(bool(unexplained))


def swap_usage():
    try:
        return subprocess.check_output(
            ["/usr/sbin/sysctl", "-n", "vm.swapusage"], text=True,
            stderr=subprocess.DEVNULL, timeout=5).strip()
    except (OSError, subprocess.SubprocessError):
        return "unavailable"


def command_run(args):
    ctx = Context()
    runner = Runner(ctx, args)
    runner.plan()
    if args.affected:
        runner.decide()
        for node in runner.nodes.values():
            if node.run:
                print(f"would run {node.name:28} {node.reason}")
        print(f"{sum(n.run for n in runner.nodes.values())} of {len(runner.nodes)} tasks would run")
        return 0
    checkout = Lock(f"checkout.{sha(os.fsencode(ctx.root))[:16]}")
    checkout.wait(note="waiting: another run is active in this checkout")
    try:
        runner.tree = Tree(ctx.root)
        runner.decide()
        return runner.execute()
    finally:
        checkout.close()


def command_inputs(args):
    ctx = Context()
    tree = Tree(ctx.root)
    scan = scan_task(tree, ctx.config, read_task(ctx.mise, args.task))
    print(f"{args.task}: " + (f"whole tree ({'; '.join(scan.whole)})" if scan.whole else f"{len(scan.files)} files"))
    for name in sorted(scan.files):
        print(name)
    return 0


# ---------------------------------------------------------------- helper for check scripts

class Binary(NamedTuple):
    path: Path
    deps: Path
    log: Path
    reused: bool


_local = threading.local()
_held_keys, _key_locks, _registry = {}, {}, threading.Lock()
_own_slot = []


def ensure_slot():
    """A script started without the runner takes one slot before it works."""
    if os.environ.get("CHECK_UNDER_RUNNER"):
        return
    with _registry:
        started = time.monotonic()
        announced = False
        while not _own_slot:
            locks = try_slot()
            if locks:
                _own_slot.extend(locks)
                waited = time.monotonic() - started
                if waited >= 1:
                    print(f"check helper: waited {waited:.1f} s for a machine slot", flush=True)
                return
            if not announced:
                print("check helper: waiting for a machine slot", flush=True)
                announced = True
            time.sleep(0.2)


@contextlib.contextmanager
def exclusive(name):
    """Hold a machine-wide resource such as the screen."""
    ensure_slot()
    held = getattr(_local, "held", None)
    if held is None:
        held = _local.held = set()
    if name in held or name in os.environ.get("CHECK_HELD", "").split(","):
        yield
        return
    started = time.monotonic()
    lock = Lock(f"res.{name}").wait(note=f"check helper: waiting for {name}")
    waited = time.monotonic() - started
    if waited >= 1:
        print(f"check helper: waited {waited:.1f} s for {name}", flush=True)
    held.add(name)
    try:
        yield
    finally:
        held.discard(name)
        lock.close()


def parallel(jobs, width=None):
    """Run (label, callable) jobs in slot-limited lanes and return results in job order.

    The first job runs on the calling thread so it can own signal handlers.
    """
    ensure_slot()
    jobs = list(jobs)
    width = slot_count() if width is None else width
    results, errors = [None] * len(jobs), {}
    pending = queue.SimpleQueue()
    for item in enumerate(jobs[1:], 1):
        pending.put(item)

    def perform(index, job):
        try:
            results[index] = job()
        except BaseException as error:
            errors[index] = error

    def line(extra):
        while True:
            locks = None
            if extra:
                while not locks:
                    if pending.empty():
                        return
                    locks = try_slot()
                    if not locks:
                        time.sleep(0.2)
            try:
                try:
                    index, (_, job) = pending.get_nowait()
                except queue.Empty:
                    return
                perform(index, job)
            finally:
                close_all(locks or [])

    threads = [threading.Thread(target=line, args=(True,)) for _ in range(min(width, len(jobs)) - 1)]
    for thread in threads:
        thread.start()
    if jobs:
        perform(0, jobs[0][1])
    line(False)
    for thread in threads:
        thread.join()
    if errors:
        first = errors[min(errors)]
        if len(errors) > 1:
            first.add_note("failed jobs: " + ", ".join(jobs[i][0] for i in sorted(errors)))
        raise first
    return results


def odin_sources(package, flags=()):
    """Static source set of a package, and the import specs that could not be resolved."""
    found, seen, todo, unresolved = {}, set(), [Path(package).resolve()], set()
    collections = {}
    for flag in flags:
        match = re.fullmatch(r"-collection:(\w+)=(.+)", flag)
        if match:
            collections[match[1]] = ROOT / match[2]
    while todo:
        directory = todo.pop()
        if directory in seen:
            continue
        seen.add(directory)
        for name in sorted(os.listdir(directory)):
            path = directory / name
            if not name.endswith((".odin", ".c", ".m", ".h")):
                continue
            found[str(path)] = file_sha(path)
            if not name.endswith(".odin"):
                continue
            text = path.read_text(errors="replace")
            specs = ODIN_IMPORT.findall(text) + [s for g in ODIN_FOREIGN.findall(text)
                                                for s in re.findall(r'"([^"]+)"', g)]
            for spec in specs:
                collection, colon, rest = spec.partition(":")
                if colon and collection not in collections:
                    if collection not in KNOWN_COLLECTIONS:
                        unresolved.add(spec)
                    continue
                target = (collections[collection] / rest if colon else directory / spec).resolve()
                if target.is_dir():
                    todo.append(target)
                elif target.is_file():
                    found[str(target)] = file_sha(target)
            for load in ODIN_LOAD.findall(text):
                target = (directory / load).resolve()
                if target.is_file():
                    found[str(target)] = file_sha(target)
    return found, unresolved


def in_source_tree(path):
    try:
        Path(path).resolve().relative_to(ROOT)
    except ValueError:
        return False
    return True


def compile_note(word):
    target = os.environ.get("CHECK_COMPILE_LOG")
    if target:
        with open(target, "a") as f:
            f.write(word + "\n")


def odin_compile(package, out, test, mode, defines, flags, timeout):
    argv = ["odin", "build", str(package), *(["-build-mode:test"] if test else []), f"-o:{mode}",
            *defines, *flags, f"-out:{out / 'binary'}", "-export-dependencies:json",
            f"-export-dependencies-file:{out / 'deps.json'}"]
    try:
        done = subprocess.run(argv, cwd=ROOT, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise CompileError(f"timeout after {timeout}s: {' '.join(argv)}")
    output = (done.stdout + done.stderr).decode("utf-8", "replace")
    (out / "compile.log").write_text("$ " + " ".join(argv) + "\n" + output)
    if done.returncode or not (out / "binary").is_file():
        raise CompileError(f"exit {done.returncode}: {' '.join(argv)}\n{output}")
    compile_note("compiled")


def stored(entry):
    """True when a published entry is complete and its binary is the published one."""
    try:
        meta = json.loads((entry / "meta.json").read_text())
        return file_sha(entry / "binary") == meta["binary"] and (entry / "deps.json").is_file() \
            and (entry / "compile.log").is_file()
    except (OSError, ValueError, KeyError, TypeError):
        return False


def remove_entry(entry):
    for current, _, _ in os.walk(entry):
        with contextlib.suppress(OSError):
            os.chmod(current, 0o700)
    shutil.rmtree(entry, ignore_errors=True)


def clean_store(limit):
    """Remove least recently used entries that nobody holds, until the store fits."""
    store = shared_dir("bin")
    entries, total = [], 0
    for entry in store.iterdir():
        key = entry.name.removeprefix(".build-").split(".")[0]
        if not re.fullmatch(r"[0-9a-f]{64}", key):
            continue
        size = 0
        with contextlib.suppress(OSError):
            size = sum(p.stat().st_size for p in entry.iterdir())
        try:
            used = (shared_dir("locks") / f"key.{key}").stat().st_mtime
        except OSError:
            used = 0
        total += size
        entries.append((not entry.name.startswith(".build-"), used, size, key, entry))
    for published, _, size, key, entry in sorted(entries):
        if published and total <= limit:
            break
        lock = try_named(f"key.{key}")
        if lock:
            remove_entry(entry)
            total -= size
            lock.close()


def odin_binary(package, *, test=False, mode="none", defines=(), flags=(), scratch=None, timeout=900):
    """A binary for package, mode, defines, flags and sources, compiled once on this machine.

    A copied or mutated source, and a build whose own flags are under test, pass
    scratch=DIR: it is built privately there and never reads or writes the store.
    """
    ensure_slot()
    defines, flags = [str(d) for d in defines], [str(f) for f in flags]
    if any("ODIN_TEST_NAMES" in d for d in defines + flags):
        raise ValueError("select tests with run_tests(names=...), not ODIN_TEST_NAMES")
    package = Path(package)
    package = (package if package.is_absolute() else ROOT / package).resolve()
    if scratch is not None:
        out = Path(scratch).resolve()
        out.mkdir(parents=True, exist_ok=True)
        odin_compile(package, out, test, mode, defines, flags, timeout)
        return Binary(out / "binary", out / "deps.json", out / "compile.log", False)
    if not in_source_tree(package):
        raise ValueError(f"{package} is not a source of this checkout; pass scratch=DIR")
    sources, unresolved = odin_sources(package, flags)
    odin = shutil.which("odin")
    if not odin:
        raise CompileError("odin is not on PATH")
    key = key_of({"package": str(package), "test": test, "mode": mode, "defines": defines, "flags": flags,
                  "sources": sources, "odin": file_sha(os.path.realpath(odin)), "os": os_items(),
                  "env": {n: os.environ.get(n) for n in
                          ("ODIN_ROOT", "SDKROOT", "DEVELOPER_DIR", "MACOSX_DEPLOYMENT_TARGET")}})
    with _registry:
        guard = _key_locks.setdefault(key, threading.Lock())
    with guard:
        entry = shared_dir("bin") / key
        result = Binary(entry / "binary", entry / "deps.json", entry / "compile.log", True)
        if key in _held_keys:
            if not stored(entry):
                raise CompileError(f"stored binary {key} changed while in use")
            compile_note("reused")
            return result
        lock = Lock(f"key.{key}")
        os.utime(shared_dir("locks") / f"key.{key}")
        lock.wait(shared=True)
        if stored(entry):
            _held_keys[key] = lock
            compile_note("reused")
            return result
        lock.close()
        lock = Lock(f"key.{key}").wait()
        built = False
        if not stored(entry):
            if entry.exists():
                remove_entry(entry)
            private = Path(tempfile.mkdtemp(prefix=f".build-{key}.", dir=shared_dir("bin")))
            try:
                odin_compile(package, private, test, mode, defines, flags, timeout)
            except BaseException:
                remove_entry(private)
                lock.close()
                raise
            deps = json.loads((private / "deps.json").read_text())
            used = [str(Path(p).resolve()) for k in ("source_files", "load_files") for p in deps.get(k, [])]
            # A wrong guess of the installation only means "not published".
            toolchain = Path(os.environ.get("ODIN_ROOT") or os.path.dirname(os.path.realpath(odin))).resolve()
            missing = [p for p in used if p not in sources and not Path(p).is_relative_to(toolchain)]
            if missing or unresolved or odin_sources(package, flags) != (sources, unresolved):
                # Not provably this key: hand it out privately and publish nothing.
                lock.close()
                kept = Path(tempfile.mkdtemp(prefix="unpublished."))
                shutil.copytree(private, kept, dirs_exist_ok=True)
                remove_entry(private)
                return Binary(kept / "binary", kept / "deps.json", kept / "compile.log", False)
            write_atomic(private / "meta.json", json.dumps({"binary": file_sha(private / "binary")}))
            for name in ("binary", "deps.json", "compile.log", "meta.json"):
                os.chmod(private / name, 0o555 if name == "binary" else 0o444)
            os.sync()
            os.rename(private, entry)
            os.chmod(entry, 0o555)
            built = True
        else:
            compile_note("reused")
        lock.close()
        lock = Lock(f"key.{key}").wait(shared=True)
        if not stored(entry):
            lock.close()
            raise CompileError(f"published binary {key} did not verify")
        _held_keys[key] = lock
    if built:
        limit = load_config().get("store_gib", 6) * 2 ** 30
        clean_store(limit)
    return result._replace(reused=not built)


def run_tests(binary, names=None, *, count=None, env=None, timeout=900, expect_fail=False):
    """Run exactly the named tests (package.test) of a test binary, or all count of them."""
    ensure_slot()
    path = binary.path if isinstance(binary, Binary) else Path(binary)
    argv = [str(path)]
    if names is not None:
        names = list(names)
        if not names or len(set(names)) != len(names) or not all(re.fullmatch(r"\w+\.\w+", n) for n in names):
            raise SelectionError(f"test names must be distinct package.test names: {names}")
        count = len(names)
        argv.append("-tests:" + ",".join(names))
    if count is None:
        raise SelectionError("run_tests needs names or count")
    try:
        done = subprocess.run(argv, cwd=ROOT, env=env, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise SelectionError(f"timeout after {timeout}s: {' '.join(argv)}")
    output = (done.stdout + done.stderr).decode("utf-8", "replace")
    finished = re.findall(r"Finished (\d+) tests?", output)
    if "No test found" in output or finished != [str(count)]:
        raise SelectionError(f"expected exactly {count} tests to run, saw {finished}: {' '.join(argv)}\n{output}")
    if (done.returncode != 0) != expect_fail:
        raise SelectionError(f"exit {done.returncode}, expected {'failure' if expect_fail else 'success'}: "
                             f"{' '.join(argv)}\n{output}")
    return output


def main(argv):
    if argv[:1] == ["_task"] and len(argv) == 2:
        return supervise(argv[1])
    parser = argparse.ArgumentParser(prog="check_runner.py")
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run")
    run.add_argument("tasks", nargs="*")
    run.add_argument("--all", action="store_true", help="suite plus the extra tasks")
    run.add_argument("--force", action="store_true", help="ignore recorded passes")
    run.add_argument("--affected", action="store_true", help="say what would run; run nothing")
    run.add_argument("--jobs", type=int)
    inputs = sub.add_parser("inputs")
    inputs.add_argument("task")
    times = sub.add_parser("times")
    times.add_argument("log")
    args = parser.parse_args(argv)
    try:
        return {"run": command_run, "inputs": command_inputs, "times": command_times}[args.command](args)
    except ConfigError as e:
        print(f"check runner: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
