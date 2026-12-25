"""Compile reuse: one compile per key, never a half or changed binary, exactly the named tests."""
import hashlib
import os
import shutil
import subprocess
import unittest

from support import FIXTURE, ODIN, PYTHON, Case, kill, script, wait_for

CALL = """import hashlib, sys
sys.path.insert(0, sys.argv[1])
import check_runner
options = eval(sys.argv[2])
b = check_runner.odin_binary("pkg", **options)
print(hashlib.sha256(b.path.read_bytes()).hexdigest(), b.reused, b.path)
"""


class Store(Case):
    def setUp(self):
        super().setUp()
        script(self.tools / "odin", ODIN)
        self.project = self.repo({"a": (["true"], [])}, files={"pkg/a.odin": "package pkg\n"})

    def env(self):
        return super().env() | {"CHECK_UNDER_RUNNER": "1"}

    def popen(self, options="{'test': True}"):
        proc = subprocess.Popen([PYTHON, "-B", "-c", CALL, str(self.project / "scripts"), options],
                                cwd=self.project, env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True)
        self.processes.append(proc)
        return proc

    def binary(self, options="{'test': True}", code=0):
        proc = self.popen(options)
        out, err = proc.communicate(timeout=300)
        self.assertEqual(proc.returncode, code, out + err)
        return out.split(maxsplit=2) if code == 0 else err

    def compiles(self):
        path = self.tools / "compiles"
        return len(path.read_text().split()) if path.exists() else 0

    def store(self):
        root = self.build / "check-runner" / "bin"
        return sorted(p.name for p in root.iterdir()) if root.exists() else []

    def test_eight_callers_compile_once(self):
        (self.tools / "delay").write_text("1")
        procs = [self.popen() for _ in range(8)]
        results = [p.communicate(timeout=300) for p in procs]
        self.assertEqual([p.returncode for p in procs], [0] * 8, results)
        self.assertEqual(len({out.split()[0] for out, _ in results}), 1)
        self.assertEqual(self.compiles(), 1)

    def test_killed_builder_leaves_nothing_usable(self):
        (self.tools / "delay").write_text("60")
        builder = self.popen()
        wait_for(lambda: self.compiles() == 1, what="the compile to start")
        kill(builder.pid)
        builder.wait()
        (self.tools / "delay").unlink()
        digest, reused, path = self.binary()
        self.assertEqual((self.compiles(), reused), (2, "False"))
        with open(path.strip(), "rb") as f:
            self.assertNotEqual(f.read(), b"half")

    def test_changed_binary_is_rebuilt_and_entries_are_read_only(self):
        digest, _, path = self.binary()
        path = self.build / "check-runner" / "bin" / self.store()[0] / "binary"
        self.assertEqual(path.stat().st_mode & 0o222, 0)
        self.assertEqual(path.parent.stat().st_mode & 0o222, 0)
        self.assertEqual(self.binary()[1], "True")
        path.chmod(0o755)
        with open(path, "ab") as f:
            f.write(b"x")
        again = self.binary()
        self.assertEqual((again[0], again[1], self.compiles()), (digest, "False", 2))

    def test_copies_stay_out_and_every_option_keys(self):
        self.binary()
        before = self.store()
        copy = self.base / "mutant"
        shutil.copytree(self.project / "pkg", copy)
        call = (f"import sys; sys.path.insert(0, {str(self.project / 'scripts')!r}); import check_runner;"
                f"check_runner.odin_binary({str(copy)!r}, test=True, **eval(sys.argv[1]))")
        refused = subprocess.run([PYTHON, "-B", "-c", call, "{}"], cwd=self.project, env=self.env(),
                                 capture_output=True, text=True)
        self.assertIn("pass scratch=DIR", refused.stderr)
        subprocess.run([PYTHON, "-B", "-c", call, f"{{'scratch': {str(self.base / 'scratch')!r}}}"],
                       cwd=self.project, env=self.env(), check=True, capture_output=True)
        self.assertEqual(self.store(), before)
        for options in ("{'test': False}", "{'test': True, 'mode': 'speed'}",
                        "{'test': True, 'defines': ['-define:A=1']}", "{'test': True, 'flags': ['-vet']}"):
            self.assertEqual(self.binary(options)[1], "False", options)
        self.assertEqual(len(self.store()), 5)
        self.assertIn("run_tests", self.binary("{'defines': ['-define:ODIN_TEST_NAMES=a.b']}", code=1))

    def test_cleanup_keeps_what_is_held(self):
        with open(self.project / "check-runner.toml", "a") as f:
            f.write("store_gib = 0.00000001\n")
        hold = (f"import sys, time; sys.path.insert(0, {str(self.project / 'scripts')!r}); import check_runner;"
                "check_runner.odin_binary('pkg', test=True); print('held', flush=True); time.sleep(120)")
        holder = subprocess.Popen([PYTHON, "-B", "-c", hold], cwd=self.project, env=self.env(),
                                  stdout=subprocess.PIPE, text=True)
        self.processes.append(holder)
        self.assertEqual(holder.stdout.readline().strip(), "held")
        held = self.store()
        self.binary("{'test': True, 'mode': 'speed'}")
        middle = [k for k in self.store() if k not in held]
        self.binary("{'test': True, 'mode': 'size'}")
        now = self.store()
        self.assertTrue(set(held) <= set(now), now)
        self.assertFalse(set(middle) & set(now), now)


class RealOdin(Case):
    def setUp(self):
        super().setUp()
        self.odin = shutil.which("odin")
        self.assertIsNotNone(self.odin, "odin is required")
        files = {str(p.relative_to(FIXTURE.parent)): p.read_text() for p in FIXTURE.rglob("*") if p.is_file()}
        self.project = self.repo({"a": (["true"], [])}, files=files)

    def helper(self, body, call="c.odin_binary('fixture', test=True)"):
        code = (f"import sys; sys.path.insert(0, {str(self.project / 'scripts')!r}); import check_runner as c\n"
                f"b = {call}\nprint('REUSED', b.reused, b.path)\n{body}")
        env = self.env()
        env["PATH"] = f"{env['PATH']}:{shutil.os.path.dirname(self.odin)}"
        env["CHECK_UNDER_RUNNER"] = "1"
        done = subprocess.run([PYTHON, "-B", "-c", code], cwd=self.project, env=env, capture_output=True,
                              text=True, timeout=1800)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done.stdout

    def program(self, package, collection=None):
        """Build package and return (was it reused, what it printed)."""
        flags = f", flags=['-collection:col={collection}']" if collection else ""
        body = "import subprocess\nprint(subprocess.check_output([str(b.path)], text=True))\n"
        lines = self.helper(body, f"c.odin_binary({package!r}{flags})").splitlines()
        return lines[0].split()[1], lines[1]

    def library(self, directory, value):
        archive = directory / "libf.a"
        (directory / "f.c").write_text(f"int f_value(void) {{ return {value}; }}\n")
        for argv in (["cc", "-c", "f.c", "-o", "f.o"], ["ar", "rcs", str(archive), "f.o"]):
            archive.unlink(missing_ok=True) if argv[0] == "ar" else None
            subprocess.run(argv, cwd=directory, check=True, capture_output=True)

    def test_collection_sources_are_inputs(self):
        for index, where in enumerate((self.project / "vendor/col", self.project / ".raven/col",
                                       self.base / "outside/col")):
            name = f"app{index}"
            (where / "lib").mkdir(parents=True)
            (self.project / name).mkdir()
            (self.project / name / "main.odin").write_text(
                f'package {name}\n\nimport "core:fmt"\nimport "col:lib"\n\n'
                'main :: proc() {\n\tfmt.println(lib.VALUE)\n}\n')
            source = where / "lib/lib.odin"
            source.write_text("package lib\n\nVALUE :: 1\n")
            self.assertEqual(self.program(name, where), ("False", "1"), where)
            self.assertEqual(self.program(name, where), ("True", "1"), where)
            source.write_text("package lib\n\nVALUE :: 2\n")
            self.assertEqual(self.program(name, where), ("False", "2"), where)

    def test_collection_foreign_libraries_are_inputs(self):
        where = self.project / "vendor/foreign"
        where.mkdir(parents=True)
        (self.project / "app").mkdir()
        (self.project / "app/main.odin").write_text(
            'package app\n\nimport "core:fmt"\n\nforeign import f "col:libf.a"\n\n'
            'foreign f {\n\tf_value :: proc() -> i32 ---\n}\n\nmain :: proc() {\n\tfmt.println(f_value())\n}\n')
        self.library(where, 1)
        self.assertEqual(self.program("app", where), ("False", "1"))
        self.assertEqual(self.program("app", where), ("True", "1"))
        self.library(where, 2)
        self.assertEqual(self.program("app", where), ("False", "2"))

    def test_unhashed_sources_are_not_published(self):
        (self.project / "app").mkdir()
        (self.project / "value.txt").write_text("one")
        (self.project / "app/main.odin").write_text(
            'package app\n\nimport "core:fmt"\n\nN :: "../value.txt"\n\n'
            'main :: proc() {\n\tfmt.println(string(#load(N)))\n}\n')
        store = self.build / "check-runner" / "bin"
        listing = lambda: sorted(os.listdir(store)) if store.exists() else []
        before = listing()
        self.assertEqual(self.program("app"), ("False", "one"))
        self.assertEqual(listing(), before)
        (self.project / "value.txt").write_text("two")
        self.assertEqual(self.program("app"), ("False", "two"))

    def test_exactly_the_named_tests_run(self):
        body = """
def refused(**kw):
    try:
        c.run_tests(b, **kw)
    except c.SelectionError:
        return True
    return False
assert 'Finished 2 tests' in c.run_tests(b, ['alpha.one', 'alpha.two'])
assert refused(names=['alpha.four'])
assert refused(names=['alpha.one', 'alpha.four'])
assert refused(names=['alpha.one', 'alpha.one'])
assert refused(names=['one'])
assert refused(count=4)
assert refused()
c.run_tests(b, count=3)
print('OK')
"""
        self.assertIn("OK", self.helper(body))
        first = self.helper("")
        self.assertIn("REUSED True", first)
        (self.project / "fixture/note.txt").write_text("changed\n")
        second = self.helper("")
        self.assertIn("REUSED False", second)
        self.assertNotEqual(first.split()[-1], second.split()[-1])
        (self.project / "fixture/dep/dep.odin").write_text("package dep\n\nZERO :: 0 // edited\n")
        self.assertIn("REUSED False", self.helper(""))


if __name__ == "__main__":
    unittest.main()
