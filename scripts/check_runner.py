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
from collections import defaultdict, deque
from functools import cached_property
from typing import NamedTuple

SELF = Path(__file__).resolve()
ROOT = SELF.parents[1]
CONFIG_FILE = "check-runner.toml"
STATUSES = ("passed", "failed", "timed out", "stopped")
TOKEN = "CHECK_RUN_TOKEN"
POLL = 0.05
INPUT_POLICY = 2
# These are private to one run and carry no inputs to a verdict.
MISE_RUN_PATHS = {"MISE_CACHE_DIR": "mise-cache", "MISE_STATE_DIR": "mise-state",
                  "MISE_GLOBAL_CONFIG_FILE": "mise-global.toml"}
RUN_ENV = frozenset(("TMPDIR", "TMP", "TEMP", TOKEN, "CHECK_UNDER_RUNNER", "CHECK_HELD",
                     "CHECK_COMPILE_LOG", "CHECK_WAIT_LOG", *MISE_RUN_PATHS))
FIXED_ENV = {"TERM": "dumb", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
             "GIT_OPTIONAL_LOCKS": "0", "MISE_OFFLINE": "1", "PYTHONDONTWRITEBYTECODE": "1"}
SKIP_NAMES = frozenset((".git", "__pycache__", ".DS_Store", ".raven", "_apalache-out"))
RAVEN_OUTPUT_SLOTS = (".raven", "_apalache-out")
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
TOP_KEYS.update(("not_paths", "shared", "submodule_outputs", "switches", "relocatable", "env_values", "outside"))
TASK_KEYS = {"exclusive", "reads", "ignore", "after", "timeout_minutes", "pass_env", "slow_reason"}
REASONS = {"always", "nested_sandbox", "localhost", "git", "slow_reason"}
TASK_KEYS.update(REASONS | {"retained"})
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
    def strings(label, value, paths=False, allow_empty=False):
        if not isinstance(value, list) or any(
            not isinstance(v, str) or (not v and not allow_empty) or (paths and ".." in Path(v).parts)
            for v in value
        ):
            raise ConfigError(f"{CONFIG_FILE}: {label} must be a list of valid strings")

    def reasons(label, value):
        if not isinstance(value, dict) or any(not isinstance(v, str) or not v.strip() for v in value.values()):
            raise ConfigError(f"{CONFIG_FILE}: {label} requires non-empty reasons")

    for key in ("not_paths", "shared", "submodule_outputs"):
        strings(key, config.get(key, []), paths=key != "not_paths")
    if "relocatable" in config:
        reasons("relocatable", {"relocatable": config["relocatable"]})
    values = config.get("env_values", {})
    if not isinstance(values, dict) or any(not isinstance(value, str) for value in values.values()):
        raise ConfigError(f"{CONFIG_FILE}: env_values must be a table of strings")
    switches = config.get("switches", {})
    if not isinstance(switches, dict):
        raise ConfigError(f"{CONFIG_FILE}: switches must be a table")
    for name, values in switches.items():
        strings(f"switches.{name}", values, allow_empty=True)
        if name in RUN_ENV or name in FIXED_ENV or name in (RELEASE, CONTROLS, "MISE_TASK_DIR", "MISE_TRUSTED_CONFIG_PATHS"):
            raise ConfigError(f"{CONFIG_FILE}: reserved switch {name}")
    outside = config.setdefault("outside", {})
    if not isinstance(outside, dict) or set(outside) - {"keyed", "stores", "listed", "mise_tools"}:
        raise ConfigError(f"{CONFIG_FILE}: invalid outside table")
    strings("outside.keyed", outside.get("keyed", []), paths=True)
    strings("outside.mise_tools", outside.get("mise_tools", []))
    if any(not re.fullmatch(r"[^@]+@[^@]+", tool) for tool in outside.get("mise_tools", [])):
        raise ConfigError(f"{CONFIG_FILE}: outside.mise_tools requires NAME@VERSION")
    for key in ("stores", "listed"):
        reasons(f"outside.{key}", outside.get(key, {}))
        strings(f"outside.{key}", list(outside.get(key, {})), paths=True)
    if not isinstance(config["tasks"], dict):
        raise ConfigError(f"{CONFIG_FILE}: tasks must be a table")
    for name, entry in config["tasks"].items():
        if not isinstance(entry, dict):
            raise ConfigError(f"{CONFIG_FILE}: task {name} must be a table")
        reasons(f"task {name}", {k: entry[k] for k in REASONS & entry.keys()})
        bad = set(entry) - TASK_KEYS
        if bad:
            raise ConfigError(f"{CONFIG_FILE}: task {name}: unknown keys {sorted(bad)}")
        reads = entry.get("reads", [])
        strings(f"task {name} reads", [reads] if isinstance(reads, str) else reads, paths=True)
        strings(f"task {name} retained", entry.get("retained", []), paths=True)
        strings(f"task {name} pass_env", entry.get("pass_env", []))
        if any(not path.startswith(("$raven/", "$build/")) for path in entry.get("retained", [])):
            raise ConfigError(f"{CONFIG_FILE}: task {name}: retained paths need $raven/ or $build/")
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
    if not isinstance(env, dict) or not all(isinstance(v, str) and "{{" not in v for v in env.values()):
        raise ConfigError(f"task {name}: env values must be plain strings")
    shell = shlex.split(raw.get("shell", "sh -c -e"))
    return Task(name, lists["run"], dict(env), shell, lists["depends"], lists["wait_for"])


# ---------------------------------------------------------------- inputs

def git_environment():
    return {**{name: value for name, value in os.environ.items() if not name.startswith("GIT_")}, **FIXED_ENV}


def git(root, *args):
    env = git_environment()
    done = subprocess.run(["git", "-C", str(root), *args], capture_output=True, env=env)
    if done.returncode:
        raise ConfigError(f"git {' '.join(args)}: {done.stderr.decode(errors='replace').strip()}")
    return done.stdout.decode("utf-8", "surrogateescape")


class Tree:
    """Checkout observations shared by every task in one snapshot."""

    def __init__(self, root=ROOT, tools=(), submodule_outputs=()):
        self.root, self.tools = root, tuple(tools)
        self.files, self.links = set(), {}
        self.dirs, self.below = defaultdict(list), defaultdict(list)
        self.errors, self.filesystem, self.ignored_entries = [], {}, {}
        self.submodule_outputs = tuple(submodule_outputs)
        self.ignored = {name.rstrip("/") for name in git(
            root, "ls-files", "-z", "-o", "-i", "--exclude-standard", "--directory").split("\0")
                        if name and not self.excluded(name)}
        for name in git(root, "ls-files", "-z", "-co", "--exclude-standard").split("\0"):
            if name and not self.excluded(name):
                self.add(name)
        self.submodules = self.module_paths(root)
        def module_ignores(directory):
            path = root / directory
            if not (path / ".git").exists():
                return
            names = git(path, "ls-files", "-z", "-o", "-i", "--exclude-standard", "--directory")
            for leaf in filter(None, names.split("\0")):
                name = directory + "/" + leaf.rstrip("/")
                if not self.excluded(name):
                    self.ignored.add(name)
            for inner in self.module_paths(path):
                module_ignores(directory + "/" + inner)

        for directory in self.submodules:
            module_ignores(directory)
        self.module_items = {}
        self.texts = {}
        self.file_snapshots = {}
        self.listings = {}
        self.permissions = {}
        self.walk("", False)
        self.directory_children = defaultdict(set)
        for directory in self.filesystem:
            parent, _, name = directory.rpartition("/")
            self.directory_children[parent].add(name)

    @staticmethod
    def module_paths(root):
        modules = root / ".gitmodules"
        return (re.findall(r"^\s*path\s*=\s*(.+?)\s*$", modules.read_text(), re.M)
                if modules.is_file() else [])

    def excluded(self, name):
        return (not SKIP_NAMES.isdisjoint(name.split("/"))
                or any(name == prefix or name.startswith(prefix + "/")
                       for prefix in (*self.tools, *self.submodule_outputs)))

    def add(self, name):
        try:
            info = os.lstat(self.root / name)
        except FileNotFoundError:
            return
        if stat.S_ISLNK(info.st_mode):
            self.links[name] = os.readlink(self.root / name)
        elif not stat.S_ISREG(info.st_mode):
            return
        self.files.add(name)
        parent = name.rpartition("/")[0]
        self.dirs[parent].append(name)
        while parent:
            self.below[parent].append(name)
            parent = parent.rpartition("/")[0]

    def walk(self, directory, ignored):
        try:
            names = entries(self.root / directory, SKIP_NAMES)
            visible = []
            for leaf, kind in names:
                name = f"{directory}/{leaf}" if directory else leaf
                if self.excluded(name):
                    continue
                visible.append([leaf, kind])
                hidden = ignored or name in self.ignored
                if hidden:
                    self.ignored_entries[name] = kind
                if kind == "d":
                    self.walk(name, hidden)
                elif kind == "l" and not hidden:
                    self.links[name] = os.readlink(self.root / name)
            if not ignored:
                self.filesystem[directory] = visible
        except OSError:
            self.errors.append(f"unreadable: {directory or '.'}")

    @property
    def all_dirs(self):
        return self.filesystem.keys()

    def under(self, directory):
        return self.below.get(directory, ())

    def text(self, name):
        if name not in self.texts:
            self.texts[name] = (self.root / name).read_text(errors="replace")
        return self.texts[name]

    def file_snapshot(self, name, digests):
        if name not in self.file_snapshots:
            path = self.root / name
            info = path.lstat()
            if not (stat.S_ISLNK(info.st_mode) or stat.S_ISREG(info.st_mode)):
                raise OSError(f"unsupported file kind: {name}")
            stamp = (info.st_size, info.st_ino, info.st_ctime_ns)
            self.file_snapshots[name] = (digests.of(path, info), stamp)
        return self.file_snapshots[name]

    def listing(self, directory):
        if directory not in self.listings:
            names = self.filesystem.get(directory)
            if names is None:
                names = [[leaf, file_kind] for leaf, file_kind in entries(self.root / directory, SKIP_NAMES)
                         if not self.excluded(f"{directory}/{leaf}")]
            self.listings[directory] = canonical(names)
        return self.listings[directory]

    def modules(self, digests):
        if not self.module_items:
            self.module_items.update((name, canonical(submodule_state(
                self.root / name, digests, self.root, self.excluded))) for name in self.submodules)
        return self.module_items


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
MISE_COMMAND = re.compile(r"\bmise\b")
KNOWN_COLLECTIONS = ("core", "base", "vendor", "system")
# A git call in shell text: any global options, the subcommand and the word after it.
GIT_SHELL = re.compile(r"\bgit(?:[ \t]+(?:-[Cc][ \t]+\S+|-\S+))*[ \t]+([a-z][\w-]*)(?:[ \t]+([\w-]+))?")
# A sibling repository is outside the checkout, where no Git state is an input.
GIT_SIBLING = re.compile(r'''-C[ \t]+["']?\.\./(?!\.\.)''')
# These need only declared files and the Git state that task_inputs adds to the key.
GIT_STATE = ("show", "cat-file", "submodule", "config")


class Scan:
    """Derive the files a task can depend on. The result is enforced by the sandbox."""

    def __init__(self, tree, containers=(), ignore=()):
        self.tree, self.containers, self.ignore = tree, set(containers), set(ignore)
        self.files, self.whole, self.git_used = set(), [], False
        self.done, self.queue, self.literal_dirs, self.words = set(), [], set(), set()
        self.collections, self.pending = {}, []
        self.checked_literals = set()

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
        if (base, word) in self.checked_literals:
            return
        self.checked_literals.add((base, word))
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
            if MISE_COMMAND.search(entry):
                self.file("mise.toml", follow=False)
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
        for directory in self.literal_dirs:
            for word in self.words & self.tree.directory_children.get(directory, set()):
                for inner in self.tree.under(f"{directory}/{word}"):
                    self.file(inner)
        self.git_used |= bool(re.search(r'''["']git["'],\s*["'](?:config|show|cat-file|submodule)["']''', text)
                              or re.search(r"\bgit\s+(?:config|show|cat-file|submodule)\b", text))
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
                text = self.tree.text(name)
                if name.endswith((".py", ".sh")) and MISE_COMMAND.search(text):
                    self.file("mise.toml", follow=False)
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
    scan = Scan(tree, config["containers"], [*config.get("not_paths", []), *entry.get("ignore", [])])
    scan.absent, scan.explicit, scan.explicit_dirs = set(), set(), set()
    scan.directory_reads, scan.errors = set(), []
    scan.commands(task.run)
    for word in [*config.get("shared", []), *as_list(entry.get("reads"))]:
        word = word.rstrip("/")
        if word == ".":
            scan.unbounded('reads = ["."]')
            continue
        if not word or Path(word).is_absolute():
            raise ConfigError(f"task {task.name}: reads needs a checkout-relative path: {word}")
        path = tree.root / word
        if path.is_symlink() or path.is_file():
            scan.file(word)
            scan.explicit.add(word)
        elif path.is_dir():
            scan.subtree(word)
            scan.explicit_dirs.add(word)
        elif not path.exists():
            scan.absent.add(word)
        else:
            scan.explicit.add(word)
    return scan.run()


class Digests:
    def __init__(self):
        self.cache = {}

    def of(self, path, info=None):
        if info is None:
            info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode):
            return "link:" + os.readlink(path)
        key = (str(path), info.st_size, info.st_ino, info.st_ctime_ns)
        if key not in self.cache:
            self.cache[key] = f"{int(bool(info.st_mode & 0o111))}:{file_sha(path)}"
        return self.cache[key]


def submodule_state(path, digests, root, excluded):
    """Checked-out revision and every local change, recursively."""
    if not (path / ".git").exists():
        return "absent"
    state = {"head": git(path, "rev-parse", "HEAD").strip(), "changes": {}}
    names = git(path, "status", "--porcelain", "-z", "--untracked-files=all", "--ignore-submodules=all",
                "--no-renames").split("\0")
    for entry in filter(None, names):
        name = entry[3:]
        target = path / name
        if not excluded(target.relative_to(root).as_posix()):
            state["changes"][name] = entry[:2] + path_state(target, digests)
    for name in filter(None, git(path, "ls-files", "-z", "-co", "--exclude-standard").split("\0")):
        target = path / name
        if not excluded(target.relative_to(root).as_posix()) and not target.is_dir():
            state["changes"].setdefault(name, path_state(target, digests))
    for inner in Tree.module_paths(path):
        state[inner] = submodule_state(path / inner, digests, root, excluded)
    return state


def kind(mode):
    return next((letter for check, letter in ((stat.S_ISREG, "f"), (stat.S_ISDIR, "d"),
                                               (stat.S_ISLNK, "l")) if check(mode)), "other")


def entries(path, skip=()):
    with os.scandir(path) as children:
        return sorted([child.name, kind(child.stat(follow_symlinks=False).st_mode)]
                      for child in children if child.name not in skip)


def link_chain(path):
    """Resolve links in any component, keeping the literal names traversed."""
    path = Path.cwd() / path
    pending, result = deque(path.parts[1:]), []
    resolved = Path(path.anchor)
    while pending:
        part = pending.popleft()
        if part == "..":
            resolved = resolved.parent
            continue
        component = resolved / part
        if not component.is_symlink():
            resolved = component
            continue
        if len(result) == 40:
            raise OSError(f"too many symlinks: {path}")
        result.append(component)
        target = Path(os.readlink(component))
        if target.is_absolute():
            resolved = Path(target.anchor)
        pending.extendleft(reversed(target.parts[1:] if target.is_absolute() else target.parts))
    return [*result, resolved]


def path_state(path, digests):
    try:
        mode = path.lstat().st_mode
    except (FileNotFoundError, NotADirectoryError):
        return "absent"
    if stat.S_ISDIR(mode):
        return "d:" + sha(canonical(content_tree(path, digests)).encode())
    if stat.S_ISREG(mode) or stat.S_ISLNK(mode):
        return "f:" + digests.of(path) if stat.S_ISREG(mode) else digests.of(path)
    raise OSError(f"unsupported file kind: {path}")


def content_tree(path, digests):
    result = {}
    for leaf, name_kind in entries(path):
        child = path / leaf
        result[leaf] = content_tree(child, digests) if name_kind == "d" else path_state(child, digests)
    return result


def inventory(path):
    """Metadata and link text for a tool installation or a keyed outside directory."""
    def visit(current, name, info):
        fields = [name, info.st_mode, info.st_size, info.st_ino, info.st_mtime_ns, info.st_ctime_ns]
        entry_kind = kind(info.st_mode)
        if entry_kind == "other":
            raise OSError(f"unsupported file kind: {current}")
        if entry_kind == "l":
            fields.append(os.readlink(current))
        rows.append(fields)
        if entry_kind == "d":
            with os.scandir(current) as children:
                for child in sorted(children, key=lambda child: child.name):
                    visit(Path(child.path), name + "/" + child.name, child.stat(follow_symlinks=False))

    rows = []
    visit(path, ".", path.lstat())
    return sha(canonical(rows).encode())


# ---------------------------------------------------------------- environment

def mise_tools(root, env, extra=()):
    """Versions, install paths and PATH entries of the tools named by mise."""
    mise = shutil.which("mise", path=env.get("PATH"))
    if not mise:
        raise ConfigError("mise is not on PATH")

    def call(*args):
        done = subprocess.run([mise, *args], cwd=root, capture_output=True, text=True, env=env, timeout=60)
        if done.returncode:
            raise ConfigError(f"mise {' '.join(args)}: {done.stderr.strip()}")
        return done.stdout

    ours = os.path.realpath(root / "mise.toml")
    tools = {}
    for name, installed in json.loads(call("ls", "--current", "--json")).items():
        for entry in installed:
            if os.path.realpath(entry.get("source", {}).get("path", "")) == ours:
                tools[name] = (entry["version"], Path(entry["install_path"]))
    for tool in extra:
        install = call("where", tool).strip()
        if not Path(install).is_absolute():
            raise ConfigError(f"mise where {tool}: expected an absolute installation path")
        name, _, version = tool.rpartition("@")
        tools[tool] = (version, Path(install))
    installs = [str(path) for _, path in tools.values()]
    paths = [p for p in call("bin-paths").splitlines()
             if any(p == i or p.startswith(i + "/") for i in installs)]
    for tool in extra:
        _, install = tools[tool]
        if not any(Path(path).is_relative_to(install) for path in paths):
            paths.append(str(install / "bin"))
    return tools, paths + [os.path.dirname(mise)], Path(mise)


def host_output(*argv):
    try:
        done = subprocess.run(argv, capture_output=True, text=True, timeout=60)
        return done.stdout.strip() if done.returncode == 0 else "unreadable"
    except (OSError, subprocess.TimeoutExpired):
        return "unreadable"


def os_items():
    return {"build": host_output("sw_vers", "-buildVersion"), "sdk": host_output("xcrun", "--show-sdk-version"),
            "xcode": host_output("xcode-select", "-p"), "cpu": platform.machine()}


def checkout_build(root, base, length):
    name = root.name
    if length == 16:
        name = re.sub(r"[^a-zA-Z0-9_.-]+", "-", name)[:64].strip(".-") or "project"
    return base / f"{name}-{sha(os.fsencode(root))[:length]}"


SYSTEM_DIRS = ("/System", "/usr", "/bin", "/sbin", "/dev", "/Library", "/private/etc",
               "/private/var/db", "/private/var/select", "/private/var/folders")


class Context:
    """Facts shared by every task key of one run."""

    def __init__(self, root=ROOT):
        self.root = root
        self.config = load_config(root)
        self.mise = load_mise(root)
        caller = os.environ
        self.base_env = {k: v for k, v in caller.items()
                         if k not in RUN_ENV
                         and (k in ("HOME", "USER", "LOGNAME", "LANG", "ODIN_BUILD_ROOT", "RAVEN_BUILD_ROOT")
                              or k.startswith("LC_") or (k.startswith("MISE_") and k.endswith("_DIR")))}
        release = caller.get(RELEASE, "")
        if release not in ("", "1"):
            raise ConfigError(f"{RELEASE} must be 1, empty or unset")
        controls = caller.get(CONTROLS, "")
        if controls not in ("", "1"):
            raise ConfigError(f"{CONTROLS} must be 1, empty or unset")
        for name, options in self.config.get("switches", {}).items():
            if name in caller:
                if caller[name] not in options:
                    raise ConfigError(f"{name} has an unsupported value")
                self.base_env[name] = caller[name]
        outside = self.config["outside"]
        self.fixed = {**FIXED_ENV, "MISE_TRUSTED_CONFIG_PATHS": str(root)}
        tools, paths, mise = mise_tools(root, {**self.base_env, **self.fixed, "PATH": caller.get("PATH", "")},
                                       outside.get("mise_tools", ()))
        self.tools = {**tools, "mise": ("", mise)}
        system = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        extra = []
        for key, value in self.mise.get("env", {}).items():
            if key == "_" and isinstance(value, dict) and set(value) <= {"path"}:
                extra = [str(Path(os.path.abspath(root / p))) for p in as_list(value.get("path"))]
            elif isinstance(value, str):
                value = self.config.get("env_values", {}).get(value, value)
                if "{{" in value:
                    raise ConfigError(f"mise.toml: unsupported [env] template for {key!r}")
                self.base_env[key] = value
            else:
                raise ConfigError(f"mise.toml: unsupported [env] entry {key!r}")
        self.base_env.pop(RELEASE, None)
        self.base_env.pop(CONTROLS, None)
        if release:
            self.base_env[RELEASE] = release
        elif controls:
            self.base_env[CONTROLS] = controls
        host = os_items()
        self.os = canonical(host)
        self.system = [Path(path) for path in SYSTEM_DIRS]
        if host["xcode"].startswith("/"):
            developer = Path(host["xcode"])
            bundle = next((parent for parent in developer.parents if parent.suffix == ".app"), developer)
            # xcrun loads the selected Xcode bundle's frameworks to resolve Apple tool shims.
            self.system.append(bundle)
            # Apple tool shims otherwise rediscover Xcode through folders the profile hides.
            self.fixed["DEVELOPER_DIR"] = host["xcode"]
            system.insert(0, str(developer / "usr/bin"))
        self.base_env["PATH"] = os.pathsep.join(dict.fromkeys(extra + paths + system))
        self.base_env.update(self.fixed)
        self.runner = file_sha(SELF)
        self.sandbox = subprocess.run(
            ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true"],
            capture_output=True).returncode == 0 if Path("/usr/bin/sandbox-exec").is_file() else False
        self.home = Path(self.base_env.get("HOME") or Path.home())
        self.build_base = self.expand(self.base_env.get("ODIN_BUILD_ROOT") or "~/.builds/odin").resolve()
        self.build = checkout_build(root, self.build_base, 12)
        self.raven = self.raven_home().resolve()
        self.keyed = {word: self.expand(word) for word in outside.get("keyed", ())}
        self.stores = [path for word in outside.get("stores", ()) for path in self.expand_many(word)]
        self.listed = [path for word in outside.get("listed", ()) for path in self.expand_many(word)]
        self.host_keyed = {name: self.expand(name) for name in (
            "/Library/Fonts", "~/Library/Fonts", "/private/etc/hosts",
            "/Library/Developer/CommandLineTools/.version")}
        if host["xcode"].startswith("/"):
            developer = Path(host["xcode"])
            self.host_keyed.update({"$xcode/version.plist": developer.parent / "version.plist",
                                    "$xcode/Info.plist": developer.parent / "Info.plist",
                                    "$xcode/SDKSettings.json": developer / "SDKs/MacOSX.sdk/SDKSettings.json",
                                    "$xcode/platform-sdk": developer /
                                    "Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/SDKSettings.json"})
        self.outside_cache = {}
        self.errors = []
        self.policy_config = sha(canonical({k: v for k, v in self.config.items() if k != "tasks"}).encode())

    def raven_home(self):
        raven = self.root / "bin/raven"
        if "bin" in self.config["tools"] and raven.is_file() and os.access(raven, os.X_OK):
            env = dict(self.base_env)
            for name in (*RUN_ENV, "RAVEN_RUN_DIR", "RAVEN_OUTPUT_DIR"):
                env.pop(name, None)
            done = subprocess.run([raven, "home", "--project", self.root], cwd=self.root, env=env,
                                  capture_output=True, text=True, timeout=30)
            path = done.stdout.strip()
            if done.returncode == 0 and path.startswith("/") and "\n" not in path:
                return Path(path)
        if (self.root / ".raven").is_symlink():
            return (self.root / ".raven").resolve()
        base = self.base_env.get("RAVEN_BUILD_ROOT") or "~/.builds/raven"
        return checkout_build(self.root, self.expand(base).resolve(), 16)

    def expand(self, word):
        if word == "~" or word.startswith("~/"):
            word = str(self.home) + word[1:]
        for label, path in (("$build", getattr(self, "build", None)), ("$raven", getattr(self, "raven", None))):
            if path is not None and (word == label or word.startswith(label + "/")):
                word = str(path) + word[len(label):]
        if word.startswith("$"):
            raise ConfigError(f"unknown outside path {word}")
        return Path(os.path.abspath(self.root / word))

    def expand_many(self, word):
        if word == "$parents":
            return [p for p in self.root.parents if p != Path("/")]
        if word == "$checks":
            return [self.build_base / "check-runner" / leaf for leaf in ("bin", "locks", "slots")]
        return [self.expand(word)]

    def task_env(self, task):
        env = dict(self.base_env)
        for name in self.config["tasks"].get(task.name, {}).get("pass_env", []):
            if name in os.environ:
                env[name] = os.environ[name]
        env.update(task.env)
        for name in (*RUN_ENV, "MISE_TASK_DIR", RELEASE, CONTROLS):
            env.pop(name, None)
        env.update({name: self.base_env[name] for name in (RELEASE, CONTROLS) if name in self.base_env})
        return {**env, **self.fixed}

    def outside_snapshot(self, path, *, metadata=True):
        key = (path, metadata)
        if key not in self.outside_cache:
            try:
                chain = link_chain(path)
                digests = Digests()
                state = [(str(link), path_state(link, digests)) for link in chain[:-1]]
                target = chain[-1]
                value = inventory(target) if metadata and target.is_dir() else path_state(target, digests)
                self.outside_cache[key] = (chain, canonical([state, value]))
            except OSError:
                self.errors.append(f"unreadable: {path}")
                self.outside_cache[key] = ([path], "unreadable")
        return self.outside_cache[key]

    @cached_property
    def tool_items(self):
        items = {}
        for name, (version, path) in self.tools.items():
            items[f"tool:{name}"] = canonical([version, str(path)])
            try:
                chain = link_chain(path)
                items[f"tool-files:{name}"] = canonical(
                    [[str(link), os.readlink(link)] for link in chain[:-1]] + [inventory(chain[-1])])
            except OSError:
                self.errors.append(f"unreadable: tool {name}")
        odin = shutil.which("odin", path=self.base_env["PATH"])
        if odin:
            items["tool:odin-executable"] = file_sha(os.path.realpath(odin))
        return items

    @cached_property
    def outside_items(self):
        items = {f"outside:{name}": self.outside_snapshot(path)[1] for name, path in self.keyed.items()}
        for name, path in self.host_keyed.items():
            items[f"outside:{name}"] = self.outside_snapshot(path)[1]
        items["outside:/"] = canonical(entries(Path("/")))
        zone = Path("/etc/localtime")
        items["zone"] = str(zone.resolve()) if zone.exists() else "absent"
        values = [host_output("defaults", "read", "-g", key)
                  for key in ("AppleInterfaceStyle", "AppleAccentColor", "AppleLocale", "AppleLanguages")]
        values.append(host_output("defaults", "read", "com.apple.universalaccess", "reduceMotion"))
        items["preferences"] = sha(canonical(values).encode())
        return items

    @cached_property
    def displays(self):
        return sha(host_output("system_profiler", "-json", "SPDisplaysDataType").encode())


# ---------------------------------------------------------------- key, records, sandbox

class Inputs(NamedTuple):
    items: dict
    files: list
    whole: list
    stamps: dict
    unbounded: list
    directory_reads: tuple = ()


def checkout_tree(ctx):
    outputs = list(ctx.config.get("submodule_outputs", ()))
    for path in (ctx.build, ctx.raven):
        if path.is_relative_to(ctx.root) and path != ctx.root and (not path.exists() or path.is_dir()):
            outputs.append(path.relative_to(ctx.root).as_posix())
    return Tree(ctx.root, ctx.config["tools"], outputs)


def path_allowed(target, allowed):
    return any(target == path or (path.is_dir() and target.is_relative_to(path)) for path in allowed)


def follow_checkout_links(ctx, tree, scan, whole):
    keyed = {ctx.outside_snapshot(path)[0][-1] for path in ctx.keyed.values()}
    seen, walked = set(), set()
    while True:
        for directory in scan.explicit_dirs - walked:
            for current, children, names in os.walk(tree.root / directory, onerror=lambda error: scan.errors.append(
                    f"unreadable: {error.filename}")):
                relative = Path(current).relative_to(tree.root)
                parent = relative.as_posix()
                scan.directory_reads.add(parent)
                children[:] = [leaf for leaf in children if not tree.excluded((relative / leaf).as_posix())]
                scan.explicit.update((relative / leaf).as_posix() for leaf in names
                                     if not tree.excluded((relative / leaf).as_posix()))
                scan.explicit.update((relative / leaf).as_posix() for leaf in children
                                     if (Path(current) / leaf).is_symlink())
        walked.update(scan.explicit_dirs)
        candidates = tree.links.keys() | scan.explicit | scan.absent
        pending = candidates - seen
        if not pending:
            return
        seen.update(pending)
        for name in sorted(pending):
            path = tree.root / name
            chain = link_chain(path)
            if len(chain) == 1:
                continue
            for target in chain:
                if not target.is_relative_to(tree.root):
                    if not path_allowed(target, keyed) and not any(
                            target in ctx.outside_snapshot(path)[0] for path in ctx.keyed.values()):
                        raise ConfigError(f"checkout link {name} leaves the checkout: {target}")
            if not (whole or name in scan.explicit or name in scan.files or any(
                    name.startswith(d + "/") for d in (*scan.explicit_dirs, *tree.submodules))):
                continue
            for target in chain:
                if not target.is_relative_to(tree.root):
                    continue
                name = target.relative_to(tree.root).as_posix()
                if tree.excluded(name):
                    raise ConfigError(f"checkout link input points into excluded output: {name}")
                if target.is_dir() and not target.is_symlink():
                    scan.subtree(name)
                    scan.explicit_dirs.add(name)
                elif os.path.lexists(target):
                    scan.file(name)
                    scan.explicit.add(name)
                else:
                    scan.absent.add(name)
        scan.run()


def task_inputs(ctx, tree, digests, task, producers, dependencies=None):
    """The key of a task, before taking the separate snapshot of its products."""
    config = ctx.config
    entry = config["tasks"].get(task.name, {})
    scan = scan_task(tree, config, task)
    whole = list(scan.whole)
    unbounded = list(tree.errors)
    if not ctx.sandbox:
        unbounded.append("no working sandbox-exec")
    follow_checkout_links(ctx, tree, scan, whole)
    unbounded.extend(scan.errors)
    files = scan.files | scan.explicit | (tree.files if whole else set())
    if (scan.git_used or entry.get("git")) and ".gitmodules" in tree.files:
        files.add(".gitmodules")
    dirs = set(tree.filesystem)
    if not whole:
        full, listed = listable(tree, files)
        granted = full | set(tree.submodules)
        dirs = full | listed
        for directory in tree.filesystem:
            parent = directory
            while parent and parent not in granted:
                parent = parent.rpartition("/")[0]
            if parent:
                dirs.add(directory)
    dirs.add("")
    for name in files:
        parent = name.rpartition("/")[0]
        while parent:
            dirs.add(parent)
            parent = parent.rpartition("/")[0]
    dirs.update(scan.directory_reads)
    for directory in dirs:
        for leaf, file_kind in tree.filesystem.get(directory, ()):
            if file_kind == "other":
                unbounded.append(f"unsupported checkout entry: {directory or '.'}/{leaf}")

    # Keep raw environment values out of the pass, including values in both mise tables.
    items = {"policy": INPUT_POLICY, "runner": ctx.runner, "os": ctx.os,
             "config": sha(canonical([ctx.policy_config, entry]).encode()),
             "task": sha(canonical([task.run, task.env, task.shell, ctx.mise.get("tools", {}),
                                    ctx.mise.get("env", {})]).encode())}
    stamps = {}
    for name in sorted(files):
        try:
            items[f"file:{name}"], stamps[name] = tree.file_snapshot(name, digests)
        except OSError:
            unbounded.append(f"unreadable: {name}")
    for directory in sorted(dirs):
        try:
            items[f"entries:{directory or '.'}"] = tree.listing(directory)
        except OSError:
            unbounded.append(f"unreadable: {directory or '.'}")
    items.update((f"absent:{name}", "absent") for name in scan.absent)
    ignored = sorted(tree.ignored_entries.items())
    # Ignored content is refused even for a whole-tree task, but its appearance is observable.
    if whole:
        try:
            ignored = [(name, file_kind, path_state(tree.root / name, digests) if file_kind != "d" else "")
                       for name, file_kind in ignored]
        except OSError:
            unbounded.append("unreadable: ignored checkout paths")
    items["ignored-names"] = canonical(ignored)
    for name, state in tree.modules(digests).items():
        items[f"submodule:{name}"] = state
    if not config.get("relocatable"):
        items["checkout"] = sha(os.fsencode(ctx.root))
    for name, value in ctx.task_env(task).items():
        if name not in ctx.fixed:
            if name == "PATH" and config.get("relocatable"):
                value = os.pathsep.join(str(Path(p).relative_to(ctx.root)) if Path(p).is_relative_to(ctx.root)
                                        else p for p in value.split(os.pathsep))
            items[f"env:{name}"] = sha(os.fsencode(value))
    items.update(ctx.tool_items)
    items.update(ctx.outside_items)
    for name in entry.get("retained", ()):
        items[f"outside:{name}"] = ctx.outside_snapshot(ctx.expand(name), metadata=False)[1]
    if "screen" in entry.get("exclusive", ()):
        items["displays"] = ctx.displays
    items.update((f"producer:{name}", key) for name, key in producers.items())
    items.update((f"dependency:{name}", key) for name, key in (dependencies or {}).items())
    if scan.git_used or entry.get("git"):
        facts, _, _, supported = git_snapshot(tree, digests)
        items.update(facts)
        if not supported:
            unbounded.append("unsupported Git ref storage")
    return Inputs(items, sorted(files), whole, stamps, unbounded + ctx.errors, tuple(sorted(scan.directory_reads)))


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
        if record["schema"] != 1 or record.get("policy") != INPUT_POLICY or record["task"] != task \
                or record["key"] != key or not isinstance(record["items"], dict) or key_of(record["items"]) != key \
                or not isinstance(record["products"], dict) \
                or not all(isinstance(v, str) for v in record["products"].values()) \
                or not all(isinstance(record[field], str) for field in ("time", "checkout")):
            return None
        return record
    except (OSError, ValueError, KeyError, TypeError):
        return None


def write_record(project, task, key, record):
    line = canonical(record)
    write_atomic(record_dir(project, task) / f"{key}.json", f"{line}\n{sha(line.encode())}\n")


def newest_record(project, task):
    paths = []
    for path in record_dir(project, task).glob("*.json"):
        try:
            paths.append((path.stat().st_mtime_ns, path))
        except FileNotFoundError:
            continue
    for _, path in sorted(paths, reverse=True):
        record = read_record(path, task)
        if record:
            return record
    return None


def listable(tree, files):
    """Directories to allow completely, and directories whose listing is allowed."""
    key = frozenset(files)
    if key in tree.permissions:
        return tree.permissions[key]
    full = {d for d, names in tree.below.items() if all(n in files for n in names)}
    listed = {d for d, names in tree.dirs.items() if d and d not in full and all(n in files for n in names)}
    listed |= {name.rpartition("/")[0] for name in files if name.endswith(".py") and "/" in name}
    tree.permissions[key] = (full, listed - full)
    return tree.permissions[key]


def task_tools(config, name, producers):
    if set(config["producers"]) & producers.keys() or name in config["producers"]:
        return config["tools"]
    return ()


def git_snapshot(tree, digests):
    if hasattr(tree, "git_facts"):
        return tree.git_facts

    def repository(root):
        dot = root / ".git"
        if not os.path.lexists(dot):
            return {"absent": True}, set(), set(), True
        work, common = map(Path, git(root, "rev-parse", "--path-format=absolute",
                                     "--absolute-git-dir", "--git-common-dir").splitlines())
        files = {dot} if dot.is_file() else set()
        groups = {"HEAD": [work / "HEAD"], "index": [work / "index"],
                  "config": [work / name for name in ("config.worktree", "commondir", "gitdir")]
                            + [common / name for name in ("config", "shallow", "info/exclude", "info/attributes")],
                  "packed-refs": [common / "packed-refs"], "branch": []}
        head = work / "HEAD"
        if head.is_file():
            ref = head.read_text().strip().removeprefix("ref: ")
            if ref.startswith("refs/") and ".." not in Path(ref).parts:
                groups["branch"].append(common / ref)
        facts = {}
        for label, paths in groups.items():
            facts[label] = [path_state(path, digests) for path in paths]
            files.update(paths)
        if dot in files:
            facts["config"].append(path_state(dot, digests))
        store = subprocess.run(["git", "-C", str(root), "config", "--local", "--get", "extensions.refStorage"],
                               capture_output=True, text=True, env=git_environment())
        supported = store.returncode == 1 or (store.returncode == 0 and store.stdout.strip() == "files")
        objects = {common / "objects"}
        todo = list(objects)
        while todo:
            directory = todo.pop()
            alternatives = directory / "info/alternates"
            if alternatives.is_file():
                facts["config"].append(path_state(alternatives, digests))
                for line in alternatives.read_text().splitlines():
                    path = (directory / line).resolve()
                    if line and path not in objects:
                        objects.add(path)
                        todo.append(path)
        return facts, files, objects, supported

    facts, files, objects, supported = repository(tree.root)
    items = {f"git:{label}": canonical(value) for label, value in facts.items()}
    modules = {}

    def nested(root):
        nonlocal supported
        for name in Tree.module_paths(root):
            child = root / name
            state, extra_files, extra_objects, ok = repository(child)
            modules[child.relative_to(tree.root).as_posix()] = state
            files.update(extra_files)
            objects.update(extra_objects)
            supported &= ok
            if child.is_dir():
                nested(child)

    nested(tree.root)
    items["git:modules"] = canonical(modules)
    tree.git_facts = items, files, objects, supported
    return tree.git_facts


def product_paths(ctx, node):
    paths = {name: ctx.root / name for name in task_tools(ctx.config, node.name, node.producers)}
    paths.update((f"$out/{name}", ctx.raven / name) for name in node.output_reads)
    return paths


def products(ctx, node):
    digests = Digests()
    result = {}
    for name, path in product_paths(ctx, node).items():
        chain = link_chain(path)
        if any(not target.is_relative_to(path.parent) for target in chain):
            raise OSError(f"product link leaves its directory: {name}")
        # Regular products and their internal links have content identity, independent of mtime.
        target = chain[-1]
        state = [path_state(link, digests) for link in chain]
        if target.is_dir():
            for current, dirs, files in os.walk(target, followlinks=False):
                for leaf in (*dirs, *files):
                    link = Path(current) / leaf
                    if link.is_symlink() and not all(p.is_relative_to(target) for p in link_chain(link)):
                        raise OSError(f"product link leaves its directory: {link}")
        result[name] = canonical(state)
    return result


def sandbox_profile(ctx, tree, node, env):
    """Read policy for both narrow and whole-tree tasks."""
    root = tree.root

    def q(path):
        return '"' + str(path).replace("\\", "\\\\").replace('"', '\\"') + '"'

    lines = ["(version 1)", "(allow default)", "(deny file-read*)", "(deny network-outbound)"]
    if node.entry.get("localhost"):
        lines.append('(allow network-outbound (remote ip "localhost:*"))')

    def rule(operation, literals=(), subpaths=()):
        filters = [f"(literal {q(path)})" for path in sorted(set(literals))]
        filters += [f"(subpath {q(path)})" for path in sorted(set(subpaths))]
        if filters:
            lines.append(f"({operation} {' '.join(filters)})")

    metadata = set()

    def allow(paths, *, directories=False):
        literals, subpaths = set(), set()
        for path in paths:
            chain = link_chain(path)
            for link in chain[:-1]:
                literals.add(link)
                metadata.update(link.parents)
            path = chain[-1]
            metadata.update(path.parents)
            if directories or path.is_dir():
                subpaths.add(path)
            else:
                literals.add(path)
        rule("allow file-read*", literals, subpaths)

    allow(ctx.system, directories=True)
    rule("deny file-read*", subpaths=[Path("/usr/local")])
    allow(path for _, path in ctx.tools.values())
    allow([*ctx.keyed.values(), *ctx.host_keyed.values()])
    allow(ctx.stores, directories=True)

    private = [ctx.build, ctx.raven, Path(env["TMPDIR"])]
    private = [path for path in private if not os.path.lexists(path) or path.is_dir()]
    allow(private, directories=True)
    retained = set()
    for folder in (ctx.build, ctx.raven):
        if folder.is_dir():
            retained.update(folder / name for name, _ in entries(folder) if folder / name != Path(env["TMPDIR"]))
    rule("deny file-read*", [ctx.build, ctx.raven], retained)

    files = set(node.inputs.files)
    full, listed = listable(tree, files)
    top = {name for name in full if name.rpartition("/")[0] not in full}
    whole = node.inputs.whole
    fatal = "deny file-read* (with send-signal SIGKILL)"
    rule("deny file-read*" if whole else fatal, subpaths=[root])
    if whole:
        rule("allow file-read*", subpaths=[root])
    else:
        rule("allow file-read*", [root, *(root / directory for directory in listed),
                                  *(root / name for name in files if not any(
                                      name.startswith(d + "/") for d in top))],
             [root / name for name in (*top, *tree.submodules)])
        # Odin probes each package entry's type before choosing its source files.
        for directory in full | listed | {""}:
            for leaf, kind in tree.filesystem.get(directory, ()):
                child = str(Path(directory) / leaf)
                if kind == "d" and child not in tree.ignored_entries:
                    metadata.add(root / child)
    for item in node.inputs.items:
        if item.startswith("entries:"):
            directory = root / item.removeprefix("entries:")
            metadata.add(directory)
    for name in files:
        metadata.update((root / name).parents)

    for name in sorted(SKIP_NAMES):
        lines.append(f'(deny file-read* (regex #"^{re.escape(str(root))}/(.*/)?{re.escape(name)}(/.*)?$"))')
    rule("deny file-read*", subpaths=[root / name for name in tree.submodule_outputs])
    # Bounded tasks keep fatal refusals for ignored sources, including ignored files in a full package.
    rule("deny file-read*" if whole else fatal,
         subpaths=[root / name for name in tree.ignored if name not in files])
    rule(fatal if not whole else "deny file-read*", subpaths=[root / name for name in ctx.config["tools"]])
    # Explicit checkout files can include an ignored leaf. Never reopen an ignored subtree.
    rule("allow file-read*", [root / name for name in files if name in tree.ignored_entries])
    rule("allow file-read*", [root / name for name in (*listed, *full) if name in tree.filesystem])
    rule("allow file-read*", [root / directory for directory in node.inputs.directory_reads])

    if any(item.startswith("git:") for item in node.inputs.items):
        _, git_files, objects, _ = git_snapshot(tree, Digests())
        rule("allow file-read*", git_files, objects)
        for path in git_files | objects:
            metadata.update(path.parents)

    # Output grants follow the checkout rules because a Raven workspace can be inside an ignored directory.
    for path in private:
        if path.is_relative_to(root):
            allow([path], directories=True)
    rule("deny file-read*", [ctx.build, ctx.raven], retained)
    rule("allow file-read*", [root / name for name in RAVEN_OUTPUT_SLOTS
                              if (root / name).is_symlink() or not os.path.lexists(root / name)])
    allow(ctx.stores, directories=True)
    allow(ctx.expand(name) for name in node.entry.get("retained", ()))
    allow((ctx.root / name for name in task_tools(ctx.config, node.name, node.producers)), directories=True)
    allow(ctx.raven / name for name in node.output_reads)
    allow(ctx.raven / name for name in node.output_writes)
    # Lock/log writes remain permitted. None of the retained pass or timing data is readable.
    rule("deny file-read*", subpaths=[ctx.build_base / "check-runner" / name for name in ("passes", "times")])
    metadata.update(Path(path) for path in ("/var", "/etc", "/tmp"))
    metadata.update((ctx.build, ctx.raven))
    # Programs such as cat inspect their inherited stdout before writing.
    metadata.update((node.log, Path(env["CHECK_COMPILE_LOG"])))
    rule("allow file-read-metadata", metadata)
    rule("allow file-read*", [Path("/"), *ctx.listed])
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
    write_atomic(spec["result"], json.dumps({"status": status, "exit": code, "started": start,
                                             "seconds": time.time() - start}))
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
        self.output_reads, self.output_writes = set(), set()
        self.before_products = self.after_products = None
        self.confined = False
        self.waited, self.waits, self.wait_note = 0.0, {}, ""


DONE_OK = ("passed", "reused", "unneeded")


def always_reason(config, nodes, name):
    entry = config["tasks"].get(name, {})
    own = entry.get("always") or entry.get("nested_sandbox")
    if own:
        return own
    return next((f"depends on {dep}" for dep in sorted(nodes[name].deps) if nodes[dep].always), None)


def first_difference(before, after):
    return next((item for item in sorted(set(before) | set(after)) if before.get(item) != after.get(item)), None)


class Runner:
    def __init__(self, ctx, args):
        self.load_before = os.getloadavg()
        self.ctx, self.args, self.config = ctx, args, ctx.config
        self.tree, self.digests = checkout_tree(ctx), Digests()
        self.finished_snapshot = None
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

    def snapshot(self):
        """Compute all keys in dependency order using only this snapshot's inputs."""
        config = self.config
        for node in self.nodes.values():
            commands = "\n".join(node.task.run)
            output_flag = r"""-out:["']?\$out/([\w.-]+)"""
            node.output_writes = set(re.findall(output_flag, commands)) - {".", ".."}
            node.output_reads = set(re.findall(r"\$out/([\w.-]+)", re.sub(output_flag, "", commands))) - {".", ".."}
            closure = self.closure(node.name)
            node.pairs = sorted(dep for dep in closure if node.output_reads & self.nodes[dep].output_writes)
            node.producers = {dep: self.nodes[dep].key for dep in sorted(closure)
                              if dep in config["producers"] or dep in node.pairs}
            dependencies = {dep: self.nodes[dep].key for dep in sorted(closure)
                            if dep not in config["producers"]}
            node.always = always_reason(config, self.nodes, node.name)
            if not node.always:
                node.inputs = task_inputs(self.ctx, self.tree, self.digests, node.task, node.producers, dependencies)
                if node.inputs.unbounded:
                    node.always = node.inputs.unbounded[0]
            else:
                node.inputs = Inputs({"always": node.always}, [], [], {}, [])
            node.key = key_of(node.inputs.items)

    def decide(self):
        config, project = self.config, self.config["project"]
        self.snapshot()
        for node in self.nodes.values():
            if not node.always and node.name not in config["producers"]:
                node.record = read_record(record_dir(project, node.name) / f"{node.key}.json", node.name)
                if node.record:
                    try:
                        current = products(self.ctx, node)
                        changed = first_difference(node.record["products"], current)
                    except OSError as error:
                        changed = str(error)
                    if changed:
                        node.reason = f"product:{changed} changed"
                        node.record = None
        needed_by = {}
        for node in reversed(list(self.nodes.values())):
            wanted = needed_by.get(node.name)
            if node.name in config["producers"]:
                named = node.name in self.args.tasks
                used = [n.name for n in self.nodes.values() if n.run and node.name in self.closure(n.name)]
                node.run = bool(named or used)
                node.reason = "named" if named else (f"{used[0]} needs it" if used else "")
            elif node.always:
                node.run, node.reason = True, f"always: {node.always}"
            elif self.args.force:
                node.run, node.reason = True, "--force"
            elif not node.record:
                node.run, node.reason = True, node.reason or self.difference(node)
            elif wanted:
                node.run, node.reason = True, wanted
            for producer in node.pairs:
                if node.run:
                    used = sorted(node.output_reads & self.nodes[producer].output_writes)[0]
                    needed_by[producer] = f"{node.name} needs $out/{used}"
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
        build = self.ctx.build
        base = build / "check-runner"
        base.mkdir(parents=True, exist_ok=True)
        build.mkdir(parents=True, exist_ok=True)
        self.logs = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%d-%H%M%S-"), dir=base))
        self.tmp = build
        started, load = time.time(), getattr(self, "load_before", None)
        if load is None:
            load = os.getloadavg()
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
                try:
                    self.start(node)
                except (OSError, subprocess.SubprocessError) as error:
                    close_all(node.locks)
                    if hasattr(node, "spec"):
                        node.spec.unlink(missing_ok=True)
                    if hasattr(node, "run_dir"):
                        shutil.rmtree(node.run_dir, ignore_errors=True)
                    node.status = "failed"
                    print(f"FAIL    {node.name:28} could not start: {error}", flush=True)
                else:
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
                    "CHECK_COMPILE_LOG": str(self.logs / f"{stem}.compiles"),
                    "CHECK_WAIT_LOG": str(self.logs / f"{stem}.waits")})
        (run_dir / "mise-cache").mkdir()
        (run_dir / "mise-state").mkdir()
        (run_dir / "mise-global.toml").touch()
        env.update({name: str(run_dir / path) for name, path in MISE_RUN_PATHS.items()})
        node.token = token
        node.log, node.result = self.logs / f"{stem}.log", self.logs / f"{stem}.result"
        profile = None
        if not node.always:
            profile = self.logs / f"{stem}.sb"
            try:
                node.before_products = products(self.ctx, node)
            except OSError as error:
                print(f"{node.name}: products unavailable: {error}", flush=True)
            profile.write_text(sandbox_profile(self.ctx, self.tree, node, env))
            node.confined = True
        spec = {"run": task.run, "shell": task.shell, "env": env, "cwd": str(self.ctx.root),
                "log": str(node.log), "result": str(node.result), "profile": str(profile) if profile else None,
                "timeout": 60 * node.entry.get("timeout_minutes", self.config["timeout_minutes"])}
        spec_path = self.logs / f"{stem}.spec"
        write_atomic(spec_path, json.dumps(spec))
        node.spec = spec_path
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
        self.count_waits(node, self.logs / f"{stem}.waits", result.get("started", node.started))
        if status == "passed":
            write_atomic(shared_dir("times", project) / stem, f"{node.seconds:.2f}")
            if node.confined and node.before_products is not None:
                try:
                    node.after_products = products(self.ctx, node)
                except OSError:
                    node.after_products = None
        elif status in ("failed", "timed out", "stopped"):
            (record_dir(project, node.name) / f"{node.key}.json").unlink(missing_ok=True)
        node.spec.unlink(missing_ok=True)
        shutil.rmtree(node.run_dir, ignore_errors=True)
        close_all(node.locks)
        label = {"passed": "pass", "failed": "FAIL", "timed out": "TIMEOUT", "stopped": "stopped"}[status]
        print(f"{label:7} {node.name:28} {node.seconds:.0f} s{node.wait_note}{note}", flush=True)
        if status != "passed":
            text = node.log.read_text(errors="replace") if node.log.exists() else ""
            if status == "failed" and node.confined and not node.inputs.whole \
                    and re.search(r"Killed: 9|SIGKILL|exit[ =]-?(137|9)\b", text):
                text += (f"a process was killed; it may have read a file outside the derived inputs, see "
                         f"`{SELF.name} inputs {node.name}`\n")
            sys.stdout.write(f"----- {node.name} ({node.log})\n{text}----- end of {node.name}\n")
            sys.stdout.flush()

    def count_waits(self, node, path, started):
        """Set the part of the task's time that its recorded waits cover."""
        waits = read_waits(path)
        if waits is None:
            node.wait_note = ", wait record damaged and not used"
            return
        ended = started + node.seconds
        # Adding the duration to the start can round the end up by a fraction of a tick.
        node.waited = min(max(0.0, node.seconds), covered(
            [(first, last) for first, last, _ in waits], started, ended))
        by_name = defaultdict(list)
        for first, last, name in waits:
            by_name[name].append((first, last))
        node.waits = {name: round(covered(by_name[name], started, ended), 1) for name in sorted(by_name)}
        if node.waited >= 1:
            node.wait_note = f", waited {node.waited:.0f} s"

    def fresh(self):
        if self.finished_snapshot is None:
            fresh = Runner(Context(self.ctx.root), self.args)
            fresh.plan()
            fresh.snapshot()
            self.finished_snapshot = fresh
        return self.finished_snapshot

    def record(self, node):
        """Publish only a confined pass whose task and product inputs stayed equal."""
        if not node.confined or node.name in self.config["producers"]:
            return ""
        try:
            fresh = self.fresh()
            after = fresh.nodes[node.name]
            end_products = products(fresh.ctx, after)
        except (OSError, ConfigError, KeyError, subprocess.SubprocessError) as error:
            return f", not recorded: {error}"
        changed = first_difference(node.inputs.items, after.inputs.items)
        changed = changed or first_difference(node.inputs.stamps, after.inputs.stamps)
        if node.before_products is None or node.after_products is None:
            return ", not recorded: product snapshot unavailable"
        product = (first_difference(node.before_products, end_products)
                   or first_difference(node.after_products, end_products))
        if product:
            changed = changed or f"product:{product}"
        if after.always:
            return f", not recorded: {after.always}"
        if changed:
            return f", not recorded: inputs changed ({changed})"
        write_record(self.config["project"], node.name, node.key, {
            "schema": 1, "policy": INPUT_POLICY, "task": node.name, "key": node.key,
            "items": node.inputs.items, "products": end_products,
            "seconds": round(node.seconds, 2), "time": time.strftime("%Y-%m-%d %H:%M"),
            "checkout": str(self.ctx.root), "log": str(node.log)})
        return ""

    def recheck(self):
        reused = [node for node in self.nodes.values() if node.status == "reused"]
        if not reused:
            return []
        try:
            fresh = self.fresh()
            changed = []
            for node in reused:
                after = fresh.nodes[node.name]
                item = (after.always or first_difference(node.record["items"], after.inputs.items)
                        or first_difference(node.record["products"], products(fresh.ctx, after)))
                if item:
                    changed.append((node.name, item))
            return changed
        except (OSError, ConfigError, KeyError, subprocess.SubprocessError) as error:
            return [(node.name, f"snapshot unavailable ({error})") for node in reused]

    def summary(self, wall, load):
        finishing = time.monotonic()
        for node in self.nodes.values():
            if node.status == "pending":
                node.status = "stopped"
                print(f"stopped {node.name:28} not started", flush=True)
        if not self.signal and all(node.status in DONE_OK for node in self.nodes.values()):
            for name, item in self.recheck():
                self.nodes[name].status = "changed"
                print(f"changed {name}: {item}; run again", flush=True)
        for node in self.nodes.values():
            if node.status == "passed":
                note = self.record(node)
                if note:
                    print(f"{node.name}{note}", flush=True)
        count = {s: sum(n.status == s for n in self.nodes.values())
                 for s in ("passed", "reused", "failed", "blocked", "stopped", "timed out", "changed")}
        wall += time.monotonic() - finishing
        ran = [n for n in self.nodes.values() if n.proc]
        task_time = sum(n.seconds for n in ran)
        compiles = []
        for path in self.logs.glob("*.compiles"):
            compiles += path.read_text().split()
        print(f"ran {len(ran)}, reused {count['reused']}, failed {count['failed']}, blocked {count['blocked']}, "
              f"stopped {count['stopped']}, timed out {count['timed out']}, changed {count['changed']}; {wall:.0f} s wall, "
              f"{task_time:.0f} s of task time")
        charged = {n.name: max(0.0, n.seconds - n.waited) for n in ran}
        explained, unexplained = over_limit(charged, self.config)
        idle, most = idle_start(load), idle_load()
        budget = budget_exit(self.ctx.base_env, unexplained, idle)
        report_slow(self.config, explained, unexplained, {n.name: (n.seconds, n.waited) for n in ran},
                    "" if idle else f"; not judged: load {load[0]:.1f} before the run, idle is at most {most:g}")
        load_after, swap = os.getloadavg(), swap_usage()
        print(f"load before {load}, after {load_after}; swap {swap}", flush=True)
        data = {"task_limit_seconds": self.config.get("task_limit_seconds"),
                "idle_at_start": idle, "idle_load_limit": most,
                "slow_tasks": [{"task": task, "seconds": self.nodes[task].seconds,
                                "waited_seconds": self.nodes[task].waited, "charged_seconds": seconds,
                                "reason": reason,
                                "judged": not reason and bool(budget)}
                               for task, seconds, reason in [*explained, *unexplained]],
                "swap_usage": swap,
                "wall_seconds": round(wall, 1), "task_seconds": round(task_time, 1), "load_before": load,
                "load_after": load_after, "compiled": compiles.count("compiled"),
                "binaries_reused": compiles.count("reused"), "counts": count,
                "tasks": {n.name: {"status": n.status, "seconds": round(n.seconds, 1), "reason": n.reason,
                                   "waited_seconds": round(n.waited, 1), "waits": n.waits}
                          for n in self.nodes.values()}}
        (self.logs / "summary.json").write_text(json.dumps(data, indent=1))
        print(f"log directory: {self.logs}", flush=True)
        if self.signal:
            return 128 + self.signal
        return 1 if count["failed"] + count["blocked"] + count["stopped"] + count["timed out"] + count["changed"] else budget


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


def report_slow(config, explained, unexplained, times=None, note=""):
    """Print wall time and, when times gives it as {task: (wall, waited)}, the wait beside it."""
    for task, seconds, reason in [*explained, *unexplained]:
        wall, waited = (times or {}).get(task, (seconds, 0))
        beside = f", waited {waited:.1f} s" if round(waited, 1) else ""
        print(f"above {config['task_limit_seconds']} s: {task} {wall:g} s{beside}: "
              f"{reason or 'no written reason' + note}", flush=True)


def idle_load():
    """The highest one-minute load of a machine that counts as idle: half its cores."""
    return (os.cpu_count() or 4) / 2


def idle_start(load):
    return load[0] <= idle_load()


def read_waits(path):
    """The recorded waits as [start, end, name]. A missing record is empty, a damaged one is None."""
    try:
        with Path(path).open(encoding="utf-8", newline="") as stream:
            text = stream.read()
    except FileNotFoundError:
        return []
    except (OSError, ValueError):
        return None
    if text and not text.endswith("\n"):
        return None
    waits = []
    for line in text.split("\n")[:-1]:
        try:
            record = json.loads(line)
            if not isinstance(record, list) or len(record) != 3:
                return None
            first, last, name = record
            if type(first) is not float or type(last) is not float or not isinstance(name, str) \
                    or not 0 <= first <= last < float("inf"):
                return None
        except (ValueError, TypeError, RecursionError):
            return None
        waits.append([first, last, name])
    return waits


def covered(waits, start, end):
    """Seconds between start and end inside at least one wait. Overlapping waits count once."""
    total, reached = 0.0, start
    for first, last in sorted(waits):
        first, last = max(first, reached), min(last, end)
        if last > first:
            total, reached = total + (last - first), last
    return min(total, max(0.0, end - start))


def budget_exit(environ, unexplained, idle=True):
    if unexplained and idle and not (environ.get(RELEASE) or environ.get(CONTROLS)):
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
    if args.affected:
        runner = Runner(Context(args.root), args)
        runner.plan()
        runner.decide()
        for node in runner.nodes.values():
            if node.run:
                print(f"would run {node.name:28} {node.reason}")
        print(f"{sum(n.run for n in runner.nodes.values())} of {len(runner.nodes)} tasks would run")
        return 0
    checkout = Lock(f"checkout.{sha(os.fsencode(args.root))[:16]}")
    checkout.wait(note="waiting: another run is active in this checkout")
    try:
        runner = Runner(Context(args.root), args)
        runner.plan()
        runner.decide()
        return runner.execute()
    finally:
        checkout.close()


def command_inputs(args):
    ctx = Context(args.root)
    tree = checkout_tree(ctx)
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


@contextlib.contextmanager
def recorded_wait(name):
    """Tell the runner when a wait started and ended. One appended line, so a cut wait leaves none."""
    target = os.environ.get("CHECK_WAIT_LOG")
    if not target:
        yield
        return
    started = time.time()
    try:
        yield
    finally:
        line = (json.dumps([started, time.time(), name]) + "\n").encode()
        try:
            fd = os.open(target, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_CLOEXEC, 0o600)
            try:
                if os.write(fd, line) != len(line):
                    raise OSError("short write to wait record")
            finally:
                os.close(fd)
        except OSError as error:
            print(f"check helper: wait not recorded: {error}", flush=True)


def ensure_slot():
    """A script started without the runner takes one slot before it works."""
    if os.environ.get("CHECK_UNDER_RUNNER"):
        return
    with _registry:
        if _own_slot:
            return
        with recorded_wait("machine slot"):
            started = time.monotonic()
            announced = False
            while True:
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
    with recorded_wait(name):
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
                with recorded_wait("lane slot"):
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
    parser.add_argument("--root", type=lambda value: Path(value).resolve(), default=ROOT)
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
    except (ConfigError, OSError, subprocess.SubprocessError) as e:
        print(f"check runner: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
