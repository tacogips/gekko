"""Result reuse: what causes a run and what is never believed."""
import hashlib
import os
import shutil
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from support import toml, FIXTURE, PYTHON, Case

READ_PROBE = Path(__file__).with_name("read_probe.py").read_text()

PKG = {
    "pkg/main.odin": 'package pkg\n\nimport "../mid"\n\nDATA := #load("data.txt", string)\n',
    "pkg/data.txt": "data\n",
    "mid/mid.odin": 'package mid\n\nimport "../deep"\n',
    "deep/deep.odin": "package deep\n\nDEPTH :: 2\n",
    "scripts/check.py": "import helper\nprint(helper.VALUE)\n",
    "scripts/helper.py": "VALUE = 1\n",
    "other/other.odin": "package other\n",
}


class Reuse(Case):
    def setUp(self):
        super().setUp()
        # Let the stub mise expose the interpreter selected by the project.
        # The restricted task PATH must not fall through to an Xcode Python.
        (self.tools / "tool" / "bin" / "python").symlink_to(PYTHON)

    def assert_denied(self, repo, task, path):
        before = set(self.build.rglob(f"{task}.sb"))
        output = self.run_check(repo, task, code=1)
        self.assertIn(f"denied file-read-data: {path}", output)
        self.assertIn("--- failed exit=77 ---", output)
        profiles = set(self.build.rglob(f"{task}.sb")) - before
        self.assertEqual(len(profiles), 1)
        rules = profiles.pop().read_text().splitlines()
        self.assertIn(f'(deny file-read* (with send-signal SIGKILL) (subpath "{repo}"))', rules)

    def test_fixture_uses_project_python(self):
        repo = self.repo({"version": (["python -B version.py"], [])},
                         files={"version.py": "import os, sys\n"
                                f"if not os.path.samefile(sys.executable, {PYTHON!r}): sys.exit(1)\n"})
        self.run_check(repo, "version")

    def test_killed_task_is_reported_and_not_reused(self):
        # Test real signal handling independently of a sandbox violation.
        repo = self.repo({"killed": (["kill -KILL $$"], [])})
        self.assertIn("a process was killed", self.run_check(repo, "killed", code=1))
        self.assertEqual(self.records(), [])

    def project(self, define="1", env="1"):
        tasks = (f'[tasks.odin]\nrun = "{self.mark("odin")} && echo pkg -define:X={define} > /dev/null"\n'
                 f'[tasks.odin.env]\nMODE = "{env}"\n'
                 f'[tasks.py]\nrun = "{self.mark("py")} && python -B scripts/check.py"\n')
        return self.repo(tasks, files=PKG, suite=["odin", "py"])

    def settled(self, repo):
        self.run_check(repo)
        self.clear()
        self.run_check(repo)
        self.assertEqual(self.runs(), [], "an unchanged second run must reuse")

    def expect(self, repo, names):
        self.run_check(repo)
        self.assertEqual(sorted(self.runs()), names)
        self.clear()

    def edit(self, repo, path, old, new):
        file = repo / path
        text = file.read_text()
        self.assertIn(old, text)
        file.write_text(text.replace(old, new))

    def test_transitive_odin_import(self):
        repo = self.project()
        self.settled(repo)
        self.edit(repo, "deep/deep.odin", "2", "3")
        self.expect(repo, ["odin"])

    def test_script_and_imported_module(self):
        repo = self.project()
        self.settled(repo)
        self.edit(repo, "scripts/check.py", "print", "print ")
        self.expect(repo, ["py"])
        self.edit(repo, "scripts/helper.py", "1", "2")
        self.expect(repo, ["py"])

    def test_data_file(self):
        repo = self.project()
        self.settled(repo)
        self.edit(repo, "pkg/data.txt", "data", "other")
        self.expect(repo, ["odin"])

    def test_define_and_env(self):
        repo = self.project()
        self.settled(repo)
        self.edit(repo, "mise.toml", "X=1", "X=2")
        self.expect(repo, ["odin"])
        self.edit(repo, "mise.toml", 'MODE = "1"', 'MODE = "2"')
        self.expect(repo, ["odin"])

    def test_tool_version(self):
        repo = self.project()
        self.settled(repo)
        (self.tools / "version").write_text("2.0\n")
        self.expect(repo, ["odin", "py"])

    def test_release_setting_is_part_of_the_key(self):
        seen = self.out / "seen"
        repo = self.repo(f'''[tasks.mode]\nrun = "{self.mark("mode")} && echo ${{ODIN_CHECK_RELEASE:-default}} > '{seen}'"\n''',
                         suite=["mode"])
        self.expect(repo, ["mode"])
        self.assertEqual(seen.read_text(), "default\n")
        self.release = "1"
        self.expect(repo, ["mode"])
        self.assertEqual(seen.read_text(), "1\n")
        for value in ("1", None, ""):
            self.release = value
            self.expect(repo, [])

    def test_controls_setting_is_part_of_the_key(self):
        seen = self.out / "seen"
        command = self.mark("mode") + f" && echo ${{ODIN_CHECK_CONTROLS:-default}} > '{seen}'"
        repo = self.repo({"mode": ([command], [])}, suite=["mode"])
        self.controls = "1"
        self.expect(repo, ["mode"])
        self.assertEqual(seen.read_text(), "1\n")
        self.controls = None
        self.expect(repo, ["mode"])
        self.assertEqual(seen.read_text(), "default\n")
        for value in ("1", "", None):
            self.controls = value
            self.expect(repo, [])
        self.controls = "yes"
        self.run_check(repo, code=2)
        self.assertEqual(self.runs(), [])

    def test_default_pass_is_not_a_release_pass(self):
        repo = self.repo(f'''[tasks.strict]\nrun = "{self.mark("strict")} && test -z \\"$ODIN_CHECK_RELEASE\\""\n''',
                         suite=["strict"])
        self.settled(repo)
        self.release = "1"
        self.run_check(repo, code=1)
        self.assertEqual(self.runs(), ["strict"])
        self.clear()
        self.release = None
        self.expect(repo, [])

    def test_invalid_release_setting_runs_nothing(self):
        repo = self.project()
        for value in ("0", "true", " 1"):
            self.release = value
            self.run_check(repo, code=2)
            self.assertEqual(self.runs(), [], value)
            self.assertEqual(self.records(), [], value)

    def with_submodule(self):
        library = self.base / "library"
        library.mkdir()
        (library / "lib.txt").write_text("one\n")
        self.git(library, "init", "-q")
        self.commit(library)
        repo = self.project()
        self.git(repo, "submodule", "add", "-q", str(library), "vendor/library")
        self.commit(repo)
        return repo, library

    def test_submodule_revision(self):
        repo, _ = self.with_submodule()
        self.settled(repo)
        inner = repo / "vendor/library"
        (inner / "lib.txt").write_text("two\n")
        self.commit(inner)
        self.expect(repo, ["odin", "py"])

    def test_submodule_local_edit(self):
        repo, _ = self.with_submodule()
        self.settled(repo)
        (repo / "vendor/library/lib.txt").write_text("edited\n")
        self.expect(repo, ["odin", "py"])

    def test_unrelated_changes_run_nothing(self):
        repo = self.project()
        self.settled(repo)
        self.edit(repo, "other/other.odin", "package other", "package other // changed")
        with open(repo / "mise.toml", "a") as f:
            f.write('[tasks.unrelated]\nrun = "true"\n')
        self.expect(repo, [])

    def test_new_and_deleted_files_in_a_package(self):
        repo = self.project()
        self.settled(repo)
        (repo / "mid/extra.odin").write_text("package mid\n")
        self.expect(repo, ["odin"])
        (repo / "mid/extra.odin").unlink()
        self.run_check(repo)
        # The earlier record describes exactly this tree again, so it may be reused.
        self.assertEqual(self.runs(), [])
        (repo / "deep/more.odin").write_text("package deep\n")
        self.commit(repo)
        self.expect(repo, ["odin"])
        (repo / "deep/deep.odin").unlink()
        self.expect(repo, ["odin"])

    def test_damaged_records_are_not_used(self):
        repo = self.repo({"a": ([self.mark("a")], [])})
        self.run_check(repo)
        record = self.records()[0]
        whole = record.read_bytes()
        line, digest = whole.split(b"\n")[:2]
        flipped = line.replace(b'"seconds"', b'"secondz"')
        for damaged in (whole[: len(whole) // 2], flipped + b"\n" + digest + b"\n", b"",
                        whole.replace(b'"task":"a"', b'"task":"b"'), whole + b"tail"):
            self.clear()
            record.write_bytes(damaged)
            self.run_check(repo)
            self.assertEqual(self.runs(), ["a"], damaged[:80])
        record.unlink()
        (record.parent / ".tmp-half").write_bytes(whole[:20])
        self.clear()
        self.run_check(repo)
        self.assertEqual(self.runs(), ["a"])

    def test_undeclared_read_is_fatal_by_policy(self):
        files = {"secret.txt": "one\n", "name.py": READ_PROBE}
        repo = self.repo({"a": ([f"{self.mark('a')} && python -B name.py"], [])}, files=files)
        self.assert_denied(repo, "a", repo / "secret.txt")
        self.assertEqual(self.records(), [])
        with open(repo / "check-runner.toml", "a") as f:
            f.write('[tasks.a]\nreads = ["secret.txt"]\n')
        self.clear()
        self.settled(repo)
        (repo / "secret.txt").write_text("two\n")
        self.expect(repo, ["a"])

    def test_raven_outputs_can_resolve_inside_ignored_directory(self):
        command = ('test "$RAVEN_BUILD_ROOT" = "$PWD/output" && '
                   'test "$(cat .raven/generated)" = raven && '
                   'test "$(cat _apalache-out/generated)" = apalache')
        files = {".gitignore": "/output/\n/.raven\n/_apalache-out\n",
                 "output/checkout/generated": "raven\n", "output/checkout/_apalache-out/generated": "apalache\n"}
        repo = self.repo({"read": ([command], [])}, files=files,
                         config='[tasks.read]\nretained = ["$raven/generated", "$raven/_apalache-out/generated"]\n')
        (repo / ".raven").symlink_to("output/checkout")
        (repo / "_apalache-out").symlink_to("output/checkout/_apalache-out")
        with patch.dict("os.environ", {"RAVEN_BUILD_ROOT": str(repo / "output")}):
            self.run_check(repo)

    def test_raven_outputs_can_be_created_on_fresh_checkout(self):
        create = '''
target="$RAVEN_BUILD_ROOT/$(basename "$PWD")-$1"
mkdir -p "$target/_apalache-out"
ln -s "$target" .raven
ln -s "$target/_apalache-out" _apalache-out
test -L .raven && test -L _apalache-out
echo raven > .raven/generated
echo apalache > _apalache-out/generated
test "$(cat .raven/generated)" = raven
test "$(cat _apalache-out/generated)" = apalache
'''
        for placement in ("external", "existing-ignored", "missing-ignored"):
            with self.subTest(placement=placement):
                digest = hashlib.sha256(os.fsencode(self.base / placement)).hexdigest()[:16]
                repo = self.repo({"prepare": ([f"sh -e prepare.sh {digest}"], [])},
                                 files={".gitignore": "/output/\n/.raven\n/_apalache-out\n",
                                        "read.py": READ_PROBE, "prepare.sh": create}, name=placement)
                output = self.out if placement == "external" else repo / "output" / "raven-builds"
                if placement == "existing-ignored":
                    output.mkdir(parents=True)
                    (output / "secret.txt").write_text("ignored sibling\n")
                    with (repo / "prepare.sh").open("a") as script:
                        script.write('if python -B read.py "$RAVEN_BUILD_ROOT/secret.txt"; then exit 1; '
                                     'else test "$?" -eq 77; fi\n')
                with patch.dict("os.environ", {"RAVEN_BUILD_ROOT": str(output)}):
                    self.run_check(repo, "prepare", "--force")
                self.assertEqual((repo / ".raven").resolve(), output / f"{repo.name}-{digest}")

    def test_direct_raven_output_can_be_created_inside_ignored_directory(self):
        digest = hashlib.sha256(os.fsencode(self.base / "repo")).hexdigest()[:16]
        command = (
            f'target="$RAVEN_BUILD_ROOT/repo-{digest}" && '
            'mkdir -p "$target" && echo raven > "$target/generated" && '
            'test "$(cat "$target/generated")" = raven'
        )
        repo = self.repo({"prepare": ([command], [])}, files={".gitignore": "/output/\n"})
        output = repo / "output" / "raven-builds"
        with patch.dict("os.environ", {"RAVEN_BUILD_ROOT": str(output)}):
            self.run_check(repo, "prepare", "--force")
        self.assertEqual((output / f"repo-{digest}" / "generated").read_text(), "raven\n")
        for link in (".raven", "_apalache-out"):
            self.assertFalse(os.path.lexists(repo / link))

    def test_raven_output_grant_excludes_an_ignored_file_at_the_destination(self):
        digest = hashlib.sha256(os.fsencode(self.base / "repo")).hexdigest()[:16]
        name = f"repo-{digest}"
        repo = self.repo({"read": ([f'python -B read.py "$RAVEN_BUILD_ROOT/{name}"'], [])},
                         files={".gitignore": "/output/\n", f"output/{name}": "ignored file\n", "read.py": READ_PROBE})
        with patch.dict("os.environ", {"RAVEN_BUILD_ROOT": str(repo / "output")}):
            self.assert_denied(repo, "read", repo / "output" / name)

    def test_inputs_changed_during_the_run_are_not_recorded(self):
        repo = self.repo({"a": ([f"{self.mark('a')} && echo more >> note.txt"], [])}, files={"note.txt": "x\n"})
        output = self.run_check(repo)
        self.assertIn("not recorded: inputs changed", output)
        self.assertEqual(self.records(), [])

    def test_force_and_a_later_failure(self):
        flag = self.out / "fail"
        repo = self.repo({"a": ([f"{self.mark('a')} && test ! -f '{flag}'"], [])},
                         config=f'[outside]\nkeyed = [{toml(str(flag))}]\n')
        self.settled(repo)
        self.run_check(repo, "--force")
        self.assertEqual(self.runs(), ["a"])
        flag.write_text("")
        self.run_check(repo, "--force", code=1)
        self.assertEqual(len(self.records()), 1)  # The old pass describes the state without the flag.
        self.clear()
        self.run_check(repo, code=1)
        self.assertEqual(self.runs(), ["a"])

    def test_affected_runs_nothing(self):
        repo = self.project()
        self.settled(repo)
        before = self.records()
        self.edit(repo, "pkg/data.txt", "data", "other")
        output = self.run_check(repo, "--affected")
        self.assertIn("pkg/data.txt", output)
        self.assertIn("would run odin", " ".join(output.split()))
        self.assertEqual((self.runs(), self.records()), ([], before))

    def test_git_runs_in_a_clone_and_in_a_worktree(self):
        # M11 removes access to HEAD inside a clone. Query permission first so
        # that the mutant fails without crashing Git. Still run every Git call.
        git_task = (f"{self.mark('a')} && "
                    "if test -d .git; then python -B name.py .git/HEAD; else python -B name.py .git; fi"
                    " && git show HEAD:a.txt > /dev/null && git submodule status > /dev/null"
                    " && git config --file .gitmodules --list > /dev/null")
        library = self.base / "library"
        library.mkdir()
        (library / "lib.txt").write_text("one\n")
        self.git(library, "init", "-q")
        self.commit(library)
        repo = self.repo({"a": ([git_task], []), "b": (["python -B name.py"], [])},
                         files={"a.txt": "1\n", "secret.txt": "one\n", "name.py": READ_PROBE}, suite=["a"])
        self.git(repo, "submodule", "add", "-q", str(library), "vendor/library")
        self.commit(repo)
        worktree = self.base / "worktree"
        self.git(repo, "worktree", "add", "-q", "--detach", str(worktree))
        self.git(worktree, "submodule", "update", "--init", "-q")
        self.assertTrue((repo / ".git").is_dir() and (worktree / ".git").is_file())
        for checkout in (repo, worktree):
            self.clear()
            self.run_check(checkout, "a", "--force")
            self.assertEqual(self.runs(), ["a"], checkout)
            self.assert_denied(checkout, "b", checkout / "secret.txt")

    def test_git_state_is_an_input_of_git_tasks(self):
        show = "git show HEAD:a.txt > /dev/null"
        python = "import subprocess\nsubprocess.run(['git', 'show', 'HEAD:a.txt'], check=True, capture_output=True)\n"
        tasks = {"command": ([f"{self.mark('command')} && {show}"], []),
                 "python": ([f"{self.mark('python')} && python -B show.py"], []),
                 "shell": ([f"{self.mark('shell')} && sh show.sh"], []),
                 "options": ([f"{self.mark('options')} && git -C . show HEAD:a.txt > /dev/null"], []),
                 "plain": ([self.mark("plain")], [])}
        repo = self.repo(tasks, files={"a.txt": "1\n", "show.py": python, "show.sh": show + "\n"})
        (repo / "a.txt").write_text("2\n")
        self.settled(repo)
        self.commit(repo)
        self.expect(repo, ["command", "options", "python", "shell"])

    def test_tool_directory_requires_a_producer(self):
        tasks = (
            '[tasks.build]\nrun = "python -B read.py bin/raven && cat bin/raven"\n'
            '[tasks.with_tool]\ndepends = ["build"]\nrun = "python -B read.py bin/raven && cat bin/raven"\n'
            '[tasks.without_tool]\nrun = "python -B read.py bin/raven"\n'
        )
        repo = self.repo(tasks, config='producers = ["build"]\ntools = ["bin"]\n',
                         files={".gitignore": "/bin/\n", "read.py": READ_PROBE}, suite=["with_tool", "without_tool"])
        (repo / "bin").mkdir()
        (repo / "bin/raven").write_text("tool payload\n")
        self.run_check(repo, "with_tool")
        self.assert_denied(repo, "without_tool", repo / "bin" / "raven")

    def producers(self):
        tasks = (f'[tasks.c]\nrun = "{self.mark("c")}"\n'
                 f'[tasks.p]\ndepends = ["c"]\nrun = "{self.mark("p")} && cat p.txt > /dev/null && '
                 'true -out:$out/demo"\n'
                 f'[tasks.d]\ndepends = ["p"]\nrun = "{self.mark("d")} && cat d.txt > /dev/null && '
                 'true $out/demo"\n')
        repo = self.repo(tasks, config='producers = ["c"]\n', files={"p.txt": "1\n", "d.txt": "1\n"},
                         suite=["p", "d"])
        self.run_check(repo)
        self.clear()
        return repo

    def test_producer_is_reused_without_a_running_dependant(self):
        repo = self.producers()
        self.run_check(repo, "p")
        self.assertEqual(self.runs(), [])
        self.run_check(repo, "p", "d")
        self.assertEqual(self.runs(), [])

    def test_producer_runs_for_a_running_dependant(self):
        repo = self.producers()
        (repo / "d.txt").write_text("2\n")
        self.run_check(repo, "p", "d")
        self.assertEqual(self.runs(), ["c", "p", "d"])

    def test_changed_producer_and_named_config_producer_run(self):
        repo = self.producers()
        (repo / "p.txt").write_text("2\n")
        self.run_check(repo, "p")
        self.assertEqual(self.runs(), ["c", "p"])
        self.clear()
        self.run_check(repo, "c")
        self.assertEqual(self.runs(), ["c"])


if __name__ == "__main__":
    unittest.main()
