"""Tests of observable host inputs under the runner's macOS profile."""
import ast
import hashlib
import socketserver
import threading
import os
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from support import ROOT, PYTHON, Case, script, toml, wait_for
from test_reuse import hole


class Outside(Case):
    hole = hole

    def test_mise_paths_are_private(self):
        command = (
            'test "$MISE_CACHE_DIR" = "$TMPDIR/mise-cache" && test -d "$MISE_CACHE_DIR" && '
            'test "$MISE_STATE_DIR" = "$TMPDIR/mise-state" && test -d "$MISE_STATE_DIR" && '
            'test "$MISE_GLOBAL_CONFIG_FILE" = "$TMPDIR/mise-global.toml" && '
            'test -f "$MISE_GLOBAL_CONFIG_FILE" && test ! -s "$MISE_GLOBAL_CONFIG_FILE"')
        names = ("MISE_CACHE_DIR", "MISE_STATE_DIR", "MISE_GLOBAL_CONFIG_FILE")
        fixture = self.tools / "mise"
        fixture.write_text(fixture.read_text().replace(
            'if sys.argv[1:2] == ["ls"]:', f"assert not any(name in os.environ for name in {names!r})\n"
                                         'if sys.argv[1:2] == ["ls"]:'))
        repo = self.repo({"a": ([command], [])},
                         config="[tasks.a]\npass_env = [" + ", ".join(map(toml, names)) + "]\n")
        for prefix, expected in (("first", "ran 1"), ("second", "ran 0")):
            with patch.dict(os.environ, {name: str(self.out / (prefix + name)) for name in names}):
                self.assertIn(expected, self.run_check(repo))

    def test_environment_is_keyed(self):
        names = ("USER", "LOGNAME", "HOME", "LC_ALL", "FIXTURE")
        initial = dict.fromkeys(names, "initial")
        initial["HOME"] = str(self.base / "initial-home")
        changed_home = self.base / "changed-home"
        Path(initial["HOME"]).mkdir()
        changed_home.mkdir()
        command = " && ".join(f'test "${name}" = {toml(initial[name])}' for name in names)
        repo = self.repo({"a": ([command], [])}, config='[tasks.a]\npass_env = ["FIXTURE"]\n')
        with patch.dict(os.environ, initial):
            self.run_check(repo)
            self.assertIn("ran 0", self.run_check(repo))
            for name in names:
                changed = str(changed_home) if name == "HOME" else "changed"
                with self.subTest(name=name), patch.dict(os.environ, {name: changed}):
                    self.assertIn(f"env:{name}", self.run_check(repo, code=1))

    def test_no_value_in_record(self):
        secret = "secret-" + os.urandom(12).hex()
        repo = self.repo(
            f'[env]\nTOP = "{secret}"\n[tasks.a]\nrun = "true"\n[tasks.a.env]\nLOCAL = "{secret}"\n',
            config='[tasks.a]\npass_env = ["CALLER"]\n', suite=["a"])
        with patch.dict(os.environ, {"CALLER": secret}):
            self.run_check(repo)
        self.assertTrue(self.records())
        for record in self.records():
            self.assertNotIn(secret, record.read_text())

    def test_tool_replaced_in_place(self):
        tool = self.tools / "tool/bin/probe"
        script(tool, "#!/bin/sh\necho original\n")
        stamp = tool.stat()
        command = 'test "$(probe)" = original'
        repo = self.repo({"a": ([command], [])})

        def replace():
            script(tool, "#!/bin/sh\necho modified\n")
            os.utime(tool, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))

        self.hole(repo, command, replace)

    def test_outside_file_is_refused(self):
        path = self.out / "private"
        path.write_text("secret")
        repo = self.repo({"a": ([f"cat '{path}'"], [])})
        self.assertIn("Operation not permitted", self.run_check(repo, code=1))

    def test_outside_keyed(self):
        path = self.out / "optional"
        command = f"test ! -f '{path}' || test \"$(cat '{path}')\" = valid"
        repo = self.repo({"a": ([command], [])}, config=f"[outside]\nkeyed = [{toml(str(path))}]\n")
        self.run_check(repo)
        self.assertIn("ran 0", self.run_check(repo))
        path.write_text("valid")
        self.assertIn("run     a", self.run_check(repo))
        path.write_text("invalid")
        self.run_check(repo, code=1)
        path.unlink()
        self.assertIn("ran 0", self.run_check(repo))

    def test_parent_listing_is_refused(self):
        path = self.out / "public"
        path.write_text("public")
        listed = self.base / "listed"
        listed.mkdir()
        (listed / "secret").write_text("secret")
        command = (f"stat '{self.out}' '{self.build}' >/dev/null && cat '{path}' && "
                   f"! ls '{self.out}' && ! ls '{self.build}' && ls '{listed}' && ! cat '{listed}/secret'")
        config = (f"[outside]\nkeyed = [{toml(str(path))}]\n[outside.listed]\n"
                  f'{toml(str(listed))} = "fixture listing"\n')
        repo = self.repo({"a": ([command], [])}, config=config)
        self.run_check(repo)

    def test_retained_output_is_refused(self):
        checkout = self.base / "repo"
        directory = self.build / f"repo-{hashlib.sha256(os.fsencode(checkout)).hexdigest()[:12]}"
        directory.mkdir()
        (directory / "old").write_text("stale")
        repo = self.repo({"a": ([f"cat '{directory}/old'"], [])})
        self.assertIn("Operation not permitted", self.run_check(repo, code=1))

    def test_always_and_dependant(self):
        repo = self.repo({"dep": ([self.mark("dep")], []), "a": ([self.mark("a")], ["dep"])},
                         config='[tasks.dep]\nalways = "outside service"\n', suite=["a"])
        for _ in range(2):
            self.clear()
            self.run_check(repo)
            self.assertEqual(self.runs(), ["dep", "a"])
            self.assertEqual(self.records(), [])

    def test_clock(self):
        flag = self.out / "deadline"
        flag.write_text(str(int(time.time()) + 3600))
        command = f"test \"$(date +%s)\" -lt \"$(cat '{flag}')\""
        repo = self.repo({"a": ([command], [])},
                         config=f'[outside.stores]\n{toml(str(flag))} = "fixture clock input"\n'
                                '[tasks.a]\nalways = "wall clock"\n')
        self.run_check(repo)
        flag.write_text("0")
        self.run_check(repo, code=1)
        self.assertEqual(self.records(), [])

    def test_nested_sandbox_is_never_reused(self):
        repo = self.repo({"a": (["sandbox-exec -p '(version 1)(allow default)' /usr/bin/true"], [])},
                         config='[tasks.a]\nnested_sandbox = "owns the profile"\n')
        self.run_check(repo)
        self.assertIn("ran 1", self.run_check(repo))
        self.assertEqual(self.records(), [])


    def test_git_hidden_from_the_scan(self):
        command = 'g=g; it=it; "$g$it" show HEAD:flag >/dev/null'
        repo = self.repo({"a": ([command], [])}, files={"flag": "one"})
        self.run_check(repo, code=1)
        with (repo / "check-runner.toml").open("a") as config:
            config.write('[tasks.a]\ngit = "command is assembled at runtime"\n')
        self.run_check(repo)
        self.assertIn("ran 0", self.run_check(repo))
        self.git(repo, "commit", "--amend", "-qm", "changed")
        self.assertIn("run     a", self.run_check(repo))

    def test_other_branch_is_refused(self):
        library = self.base / "library"
        library.mkdir()
        self.git(library, "init", "-q")
        self.commit(library)
        # The access probe verifies policy without sending a signal to a process.
        source = (ROOT / "tests/check_runner/read_probe.py").read_text()
        tasks = {
            "a": (["git show HEAD:flag >/dev/null && git submodule status >/dev/null"], []),
            "other": (["git rev-parse other"], []),
            "reflog": (['test -z "$(git reflog)"'], []),
            "common": (['common=$(git rev-parse --path-format=absolute --git-common-dir); '
                        f'if {PYTHON} read.py "$common/HEAD"; then exit 1; else test "$?" -eq 77; fi'], []),
        }
        repo = self.repo(tasks, files={"flag": "one", "read.py": source}, suite=["a"])
        self.git(repo, "submodule", "add", "-q", str(library), "vendor/library")
        self.commit(repo)
        self.git(repo, "branch", "other")
        worktree = self.base / "linked"
        self.git(repo, "worktree", "add", "-q", "-b", "fixture-linked", str(worktree))
        self.git(worktree, "submodule", "update", "--init", "-q")
        self.run_check(worktree, "common")
        for checkout in (repo, worktree):
            self.run_check(checkout, "other", code=1)
            self.run_check(checkout, "reflog")
            self.run_check(checkout, "a")
        self.git(repo, "update-ref", "refs/heads/other", "HEAD~")
        for checkout in (repo, worktree):
            self.assertIn("ran 0", self.run_check(checkout, "a"))

    def test_git_config_is_keyed(self):
        repo = self.repo({"a": (["git show HEAD:flag >/dev/null"], [])}, files={"flag": "one"})
        self.run_check(repo)
        for path, text in (("config.worktree", "[core]\n"), ("info/exclude", "# fixture\n"),
                           ("packed-refs", "# pack-refs with: peeled fully-peeled sorted\n")):
            (repo / ".git" / path).write_text(text)
            self.assertIn("run     a", self.run_check(repo))
        self.assertIn("ran 0", self.run_check(repo))

    def test_service_is_refused(self):
        class Handler(socketserver.StreamRequestHandler):
            def handle(self):
                self.wfile.write(self.server.answer)

        with socketserver.TCPServer(("127.0.0.1", 0), Handler) as server:
            server.answer = b"one"
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                port = server.server_address[1]
                code = ("import socket, sys; "
                        f"s = socket.create_connection(('127.0.0.1', {port}), timeout=2); "
                        "sys.exit(s.recv(10) != b'one')")
                repo = self.repo({"a": ([f"{PYTHON} -c {toml(code)}"], [])})
                self.run_check(repo, code=1)
                with (repo / "check-runner.toml").open("a") as config:
                    config.write('[tasks.a]\nalways = "external fixture service"\n')
                self.run_check(repo)
                server.answer = b"two"
                self.run_check(repo, code=1)
                self.assertEqual(self.records(), [])
            finally:
                server.shutdown()
                thread.join()

    def test_tool_changes_during_the_run(self):
        tool = self.tools / "tool/bin/probe"
        script(tool, "#!/bin/sh\nexit 0\n")
        ready = self.out / "ready"
        command = (f'probe; printf "%s\\n" "$TMPDIR/release" > {toml(str(ready))}; '
                   'until test -f "$TMPDIR/release"; do sleep 0.05; done')
        repo = self.repo({"a": ([command], [])})
        proc = self.start(repo)
        wait_for(lambda: proc.poll() is not None or (ready.exists() and ready.read_text().strip()), seconds=180)
        if not ready.exists():
            self.fail(proc.communicate(timeout=1800)[0])
        script(tool, "#!/bin/sh\nexit 1\n")
        Path(ready.read_text().strip()).touch()
        output, _ = proc.communicate(timeout=1800)
        self.assertEqual(proc.returncode, 0, output)
        self.assertIn("tool-files:tool", output)
        self.assertEqual(self.records(), [])

    def test_layout_reference(self):
        # Exercise the production reader with reduced data and a synthetic Raven home.
        module = ast.parse((ROOT / "layout/check.py").read_text())
        reader = next(n for n in module.body if isinstance(n, ast.FunctionDef) and n.name == "reference_hashes")
        repo_path = self.base / "repo"
        suffix = hashlib.sha256(os.fsencode(repo_path)).hexdigest()[:16]
        raven = self.out / f"repo-{suffix}"
        rel = "layout-reference/vector"
        expected = hashlib.sha256(b"good").hexdigest()
        code = (
            "import hashlib, os\nfrom pathlib import Path\n"
            "from types import SimpleNamespace\n"
            f"raven_output = SimpleNamespace(_home=lambda _: Path({str(raven)!r}))\n"
            f"REFERENCE_FILES = {{{rel!r}: {expected!r}}}\n"
            "Gate = ValueError\ndef sha256(path): return hashlib.sha256(path.read_bytes()).hexdigest()\n"
            + ast.unparse(reader) + '\nreference_hashes(None, os.getenv("GEKKO_REQUIRE_LAYOUT_REFERENCES") == "1")\n'
        )
        repo = self.repo({"a": (["python layout.py"], [])}, files={"layout.py": code},
                         config='[tasks.a]\nretained = ["$raven/layout-reference"]\n'
                                'pass_env = ["GEKKO_REQUIRE_LAYOUT_REFERENCES"]\n')
        with patch.dict(os.environ, {"RAVEN_BUILD_ROOT": str(self.out), "GEKKO_REQUIRE_LAYOUT_REFERENCES": "0"}):
            self.run_check(repo)
            self.assertIn("ran 0", self.run_check(repo))
            (raven / rel).parent.mkdir(parents=True)
            self.run_check(repo, code=1)
            (raven / rel).write_bytes(b"good")
            self.run_check(repo)
            with patch.dict(os.environ, {"GEKKO_REQUIRE_LAYOUT_REFERENCES": "1"}):
                self.run_check(repo)
                self.assertIn("ran 0", self.run_check(repo))
                (raven / rel).unlink()
                (raven / rel).parent.rmdir()
                self.run_check(repo, code=1)
            self.assertIn("ran 0", self.run_check(repo))


if __name__ == "__main__":
    unittest.main()
