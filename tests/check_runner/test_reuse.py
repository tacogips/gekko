"""Regression tests for the checkout inputs of a reusable pass."""
import hashlib
import json
import os
import shutil
import signal
import subprocess
import unittest
from unittest.mock import patch

from support import RUNNER, PYTHON, Case, toml, wait_for


def hole(self, repo, command, change, task="a"):
    env = self.env()
    env["PATH"] = str(self.tools / "tool/bin") + os.pathsep + env["PATH"]

    def direct():
        return subprocess.run(["/bin/sh", "-ec", command], cwd=repo, env=env,
                              capture_output=True, timeout=1800)

    self.run_check(repo, task)
    self.clear()
    self.assertIn("ran 0", self.run_check(repo, task))
    before = direct()
    self.assertEqual(before.returncode, 0, (before.stdout, before.stderr))
    change()
    after = direct()
    self.assertNotEqual(after.returncode, 0, after.stdout)
    self.assertIn("FAIL", self.run_check(repo, task, code=1))


class Reuse(Case):
    hole = hole

    def membership(self, name, condition, change, ignored=""):
        command = (f'name={name[:1]}; name="$name"{name[1:]}; folder=p; folder="$folder"kg; '
                   f'cat pkg/seed >/dev/null && {condition}')
        repo = self.repo({"a": ([command], [])}, files={"pkg/seed": "initial", ".gitignore": ignored})
        self.hole(repo, command, lambda: change(repo / "pkg" / name))

    def test_new_file_in_covered_folder(self):
        self.membership("new", 'listing=$(ls "$folder") && ! echo "$listing" | grep -Fx "$name"',
                        lambda path: path.write_text("new"), "/pkg/new\n")

    def test_new_child_folder(self):
        def create(path):
            path.mkdir()
            (path / "child").write_text("new")
        self.membership("new", 'listing=$(ls "$folder") && ! echo "$listing" | grep -Fx "$name"', create)

    def test_empty_folder(self):
        self.membership("new", 'test ! -d "pkg/$name"', lambda path: path.mkdir())

    def test_package_child_metadata_without_contents(self):
        probe = ("import os\n"
                 "package = 'pk' + 'g'\n"
                 "for name in os.listdir(package):\n"
                 "    os.stat(os.path.join(package, name))\n")
        read = "open('pk' + 'g/ch' + 'ild/value').read()\n"
        repo = self.repo({
            "a": (["cat pkg/seed >/dev/null && python probe.py"], []),
            "b": (["cat pkg/seed >/dev/null && python read.py"], []),
        }, files={"pkg/seed": "source", "pkg/child/value": "private", "probe.py": probe,
                  "read.py": read})
        self.run_check(repo, "a")
        self.assertIn("ran 0", self.run_check(repo, "a"))
        self.assertIn("137", self.run_check(repo, "b", code=1))

    def test_mise_config_is_an_input_only_for_mise_tasks(self):
        probe = """# Simulate mise reading the project configuration.
from pathlib import Path
assert Path('mi' + 'se.toml').read_text()
"""
        repo = self.repo({"a": (["python probe.py"], []), "b": (["true"], [])},
                         files={"probe.py": probe})
        self.run_check(repo)
        records = {record["task"]: record["items"]
                   for path in self.records()
                   for record in (json.loads(path.read_text().splitlines()[0]),)}
        self.assertIn("file:mise.toml", records["a"])
        self.assertNotIn("file:mise.toml", records["b"])
        self.assertIn("ran 0", self.run_check(repo))
        with (repo / "mise.toml").open("a") as config:
            config.write('[tasks.unrelated]\nrun = "false"\n')
        output = self.run_check(repo)
        self.assertIn("mise.toml changed", output)
        self.assertIn("ran 1, reused 1", output)

    def test_interrupt_keeps_completed_pass(self):
        ready = self.out / "waiting"
        repo = self.repo({"a": ([self.mark("a")], []),
                          "b": ([f"touch '{ready}'; sleep 300"], ["a"])})
        proc = self.start(repo)
        wait_for(lambda: ready.exists() or proc.poll() is not None, seconds=180)
        if not ready.exists():
            self.fail(proc.communicate(timeout=1800)[0])
        proc.send_signal(signal.SIGTERM)
        output, _ = proc.communicate(timeout=1800)
        self.assertEqual(proc.returncode, 143, output)
        self.assertIn("ran 0", self.run_check(repo, "a"))

    def test_file_becomes_folder(self):
        def replace(path):
            path.unlink()
            path.mkdir()
        self.membership("seed", "test -f pkg/seed", replace)

    def test_absent_declared_path(self):
        command = 'test ! -e optional'
        repo = self.repo({"a": ([command], [])}, config='[tasks.a]\nreads = ["optional"]\n')
        self.hole(repo, command, lambda: (repo / "optional").mkdir())

    def test_absent_ignored_path(self):
        command = 'listing=$(ls) && ! echo "$listing" | grep -Fx optional'
        repo = self.repo({"a": ([command], [])}, config='[tasks.a]\nreads = ["."]\n',
                         files={".gitignore": "/optional\n"})
        self.hole(repo, command, lambda: (repo / "optional").write_text("new"))

    def test_link_target_inside(self):
        command = 'test "$(cat alias)" = original'
        repo = self.repo({"a": ([command], [])}, files={"somewhere/value": "original"})
        (repo / "alias").symlink_to("somewhere/value")
        self.hole(repo, command, lambda: (repo / "somewhere/value").write_text("changed"))

    def test_link_leaves_checkout(self):
        target = self.out / "target"
        target.write_text("original")
        repo = self.repo({"a": (["cat alias"], [])})
        (repo / "alias").symlink_to(target)
        self.assertIn("alias", self.run_check(repo, "a", code=2))

    def test_explicit_ignored_directory_with_outside_link(self):
        target = self.out / "source"
        target.write_text("one")
        repo = self.repo({"a": (["ls ignored"], [])}, files={".gitignore": "/ignored/\n"},
                         config='[tasks.a]\nreads = ["ignored"]\n')
        (repo / "ignored/empty").mkdir(parents=True)
        (repo / "ignored/link").symlink_to(target)
        self.assertIn("ignored/link", self.run_check(repo, code=2))
        with (repo / "check-runner.toml").open("a") as config:
            config.write(f"[outside]\nkeyed = [{toml(str(target))}]\n")
        self.run_check(repo)
        self.assertIn("ran 0", self.run_check(repo))

    def test_special_file_makes_its_listing_unbounded(self):
        repo = self.repo({"a": (["ls pkg"], [])}, files={"pkg/seed": "one"})
        os.mkfifo(repo / "pkg/pipe")
        for _ in range(2):
            self.assertIn("always: unsupported checkout entry: pkg/pipe", self.run_check(repo))
            self.assertEqual(self.records(), [])

    def test_dependency_source(self):
        repo = self.repo({"dep": (["cat source"], []), "a": ([self.mark("a")], ["dep"])},
                         files={"source": "one"}, suite=["a"])
        self.run_check(repo)
        self.clear()
        self.assertIn("ran 0", self.run_check(repo))
        (repo / "source").write_text("two")
        self.run_check(repo)
        self.assertEqual(self.runs(), ["a"])

    def test_dependency_product(self):
        command = 'test "$(cat "$out/product")" = original'
        tasks = {
            "dep": (['true -out:$out/product'], []),
            "a": (['out=$RAVEN_BUILD_ROOT/product-fixture; ' + command], ["dep"]),
        }
        # The shared runner uses Raven's checkout-specific home for the pair.
        repo = self.repo(tasks, suite=["a"])
        suffix = hashlib.sha256(os.fsencode(repo)).hexdigest()[:16]
        actual = f"{repo.name}-{suffix}"
        product = self.out / actual / "product"
        product.parent.mkdir()
        product.write_text("original")
        mise = repo / "mise.toml"
        mise.write_text(mise.read_text().replace("product-fixture", actual))
        with patch.dict(os.environ, {"RAVEN_BUILD_ROOT": str(self.out)}):
            self.hole(repo, f'out="{self.out / actual}"; {command}',
                      lambda: product.write_text("changed"))

    def test_old_policy_is_ignored(self):
        repo = self.repo({"a": ([self.mark("a")], [])})
        self.run_check(repo)
        for policy in (1, None):
            self.clear()
            record, = self.records()
            line = json.loads(record.read_text().splitlines()[0])
            if policy is None:
                line.pop("policy", None)
            else:
                line["policy"] = policy
            body = json.dumps(line, sort_keys=True)
            record.write_text(f"{body}\n{hashlib.sha256(body.encode()).hexdigest()}\n")
            self.run_check(repo)
            self.assertEqual(self.runs(), ["a"])

    def test_unchanged_run_reuses(self):
        repo = self.repo({"a": (["cat value"], []), "whole": (["cat value"], []),
                          "history": (["git show HEAD:value"], [])}, files={"value": "one"},
                         config='[tasks.whole]\nreads = ["."]\n')
        self.run_check(repo)
        (repo / "__pycache__").mkdir()
        (repo / "__pycache__/junk").write_text("ignore")
        (repo / ".raven").mkdir()
        self.assertIn("ran 0, reused 3", self.run_check(repo))

    def test_change_during_the_run(self):
        self.late_checkout_change("tracked", lambda r: (r / "pkg/f").write_text("after"), "file:pkg/f")

    def test_listing_changes_during_the_run(self):
        self.late_checkout_change("listing", lambda r: (r / "pkg/new").mkdir(), "entries:pkg")

    def test_absence_changes_during_the_run(self):
        self.late_checkout_change("absence", lambda r: (r / "pkg/optional").mkdir(), "absent:pkg/optional")

    def late_checkout_change(self, name, update, item):
        self.late_change(name, {"a": (["ls pkg >/dev/null"], [])}, {"pkg/f": "before"},
                         '[tasks.a]\nreads = ["pkg/optional"]\n', lambda: update(self.base / name), item)

    def test_dependency_changes_during_the_run(self):
        self.late_change("dependency", {"a": (["true"], ["dep"]), "dep": (["cat source"], [])},
                         {"source": "old"}, "", lambda: (self.base / "dependency/source").write_text("new"),
                         "dependency:dep")

    def test_outside_changes_during_the_run(self):
        for kind in ("keyed", "retained", "product"):
            with self.subTest(name=kind), patch.dict(os.environ, {"RAVEN_BUILD_ROOT": str(self.out)}):
                name = f"late-{kind}"
                suffix = hashlib.sha256(os.fsencode(self.base / name)).hexdigest()[:16]
                raven = self.out / f"{name}-{suffix}"
                path = self.out / "keyed" if kind == "keyed" else raven / kind
                path.parent.mkdir(exist_ok=True)
                path.write_text("old")
                command = f"cat '{path}'"
                tasks = {"a": ([command], [])}
                if kind == "keyed":
                    config = f"[outside]\nkeyed = [{toml(str(path))}]\n"
                    item = f"outside:{path}"
                elif kind == "retained":
                    config, item = '[tasks.a]\nretained = ["$raven/retained"]\n', "outside:$raven/retained"
                else:
                    config, item = "", "$out/product"
                    tasks = {"a": ([f'out="{raven}"; cat "$out/product"'], ["dep"]),
                             "dep": (["true -out:$out/product"], [])}
                self.late_change(name, tasks, {}, config, lambda: path.write_text("new"), item)

    def late_change(self, name, tasks, files, config, update, item):
        ready, release = self.out / "ready", self.out / "release"
        ready.unlink(missing_ok=True)
        release.unlink(missing_ok=True)
        tasks["wait"] = ([f"touch '{ready}'; until test -e '{release}'; do sleep 0.05; done"], [])
        repo = self.repo(tasks, files=files, name=name,
                         config=config + '[tasks.wait]\nalways = "fixture synchronization"\n')
        self.run_check(repo, "a")
        proc = self.start(repo, "a", "wait")
        wait_for(lambda: ready.exists() or proc.poll() is not None, seconds=180)
        if not ready.exists():
            self.fail(proc.communicate(timeout=1800)[0])
        update()
        release.touch()
        output, _ = proc.communicate(timeout=1800)
        self.assertEqual(proc.returncode, 1, output)
        self.assertIn("changed", output)
        self.assertIn(item, output)
        self.assertIn("run     a", self.run_check(repo, "a"))

    def test_relocatable(self):
        for relocatable in (False, True):
            with self.subTest(relocatable=relocatable):
                repo = self.repo({"a": ([self.mark("a")], [])}, name=f"original-{relocatable}",
                                 config='relocatable = "path independent"\n' if relocatable else "")
                clone = self.base / f"copy-{relocatable}"
                shutil.copytree(repo, clone)
                self.run_check(repo)
                self.clear()
                self.run_check(clone)
                self.assertEqual(self.runs(), [] if relocatable else ["a"])


    def test_root_option(self):
        repo = self.repo({"a": ([self.mark("a")], [])})
        done = subprocess.run([PYTHON, "-B", RUNNER, "--root", repo, "run", "a"],
                              cwd=self.base, env=self.env(), capture_output=True, text=True, timeout=1800)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(self.runs(), ["a"])

    def test_shared_and_not_paths(self):
        repo = self.repo({"a": ([self.mark("a") + " && echo word >/dev/null"], [])},
                         config='shared = ["shared"]\nnot_paths = ["word"]\n',
                         files={"shared": "before", "word": "before"})
        self.run_check(repo)
        (repo / "word").write_text("after")
        self.assertIn("ran 0", self.run_check(repo))
        (repo / "shared").write_text("after")
        self.assertIn("run     a", self.run_check(repo))

    def test_switches_and_env_values(self):
        repo = self.repo('[env]\nGREETING = "{{ configured }}"\n'
                         '[tasks.a]\nrun = \'test "$GREETING" = hello && test "$FIXTURE" = pass\'\n',
                         config='[env_values]\n"{{ configured }}" = "hello"\n'
                                '[switches]\nFIXTURE = ["pass", "fail"]\n', suite=["a"])
        with patch.dict(os.environ, {"FIXTURE": "pass"}):
            self.run_check(repo)
            self.assertIn("ran 0", self.run_check(repo))
        with patch.dict(os.environ, {"FIXTURE": "fail"}):
            self.run_check(repo, code=1)
        with patch.dict(os.environ, {"FIXTURE": "unknown"}):
            self.run_check(repo, code=2)

    def test_mise_tools(self):
        path = self.tools / "extra/bin/fixture"
        path.parent.mkdir(parents=True)
        path.write_text("#!/bin/sh\nexit 0\n")
        path.chmod(0o755)
        repo = self.repo({"a": (["fixture"], [])}, config='[outside]\nmise_tools = ["extra@1"]\n')
        self.run_check(repo)
        self.assertIn("ran 0", self.run_check(repo))
        path.write_text("#!/bin/sh\nexit 1\n")
        self.assertIn("tool-files:extra@1", self.run_check(repo, code=1))

    def test_submodule_outputs(self):
        library = self.base / "library"
        library.mkdir()
        self.git(library, "init", "-q")
        (library / ".gitignore").write_text("/generated/\n")
        self.commit(library)
        repo = self.repo({"a": (["ls vendor/library >/dev/null"], [])},
                         config='submodule_outputs = ["vendor/library/generated"]\n')
        self.git(repo, "submodule", "add", "-q", str(library), "vendor/library")
        self.commit(repo)
        self.run_check(repo)
        (repo / "vendor/library/generated").mkdir()
        (repo / "vendor/library/generated/output").write_text("transient")
        self.assertIn("ran 0", self.run_check(repo))


if __name__ == "__main__":
    unittest.main()
