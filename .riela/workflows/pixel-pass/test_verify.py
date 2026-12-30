"""Run the real verifier with isolated command results and fresh or invalid evidence."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
from unittest.mock import patch

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output


def main():
    subprocess.run(["mise", "run", "builds:prepare"], check=True)
    source = Path(__file__).resolve()
    with tempfile.TemporaryDirectory(dir=raven_output.home()) as directory:
        root = Path(directory).resolve()
        verify = root / ".riela" / "workflows" / source.parent.name / "verify.py"
        verify.parent.mkdir(parents=True)
        shutil.copyfile(source.with_name("verify.py"), verify)
        previous = Path.cwd()
        os.chdir(root)
        try:
            for case in ("valid", "external_root", "build", "exit", "regression", "stale", "empty", "duplicate", "missing", "skip", "outside", "old", "linked", "redirect", "rewrite"):
                target = root / ("external builds" if case == "external_root" else "output")
                target.mkdir(exist_ok=True)
                calls = []

                def run(command, *, env, **kwargs):
                    if command == ["mise", "run", "builds:prepare"]:
                        assert not calls
                        return subprocess.CompletedProcess(command, 0, "")
                    calls.append(command)
                    if "GEKKO_PASS_EVIDENCE" in env and case != "stale":
                        base = Path(env["GEKKO_PASS_EVIDENCE"])
                        groups = "lean vectors quint replay debug speed deps native mutations benchmark"
                        stages = {g: g + ".log" for g in groups.split()}
                        for log in stages.values():
                            (base / log).write_text("finished")
                        if case == "old":
                            os.utime(base / "lean.log", (1, 1))
                        if case == "linked":
                            os.link(base / "lean.log", base / "alias")
                        if case == "redirect":
                            (base / "inside").symlink_to(".", target_is_directory=True)
                            stages["lean"] = "inside/lean.log"
                        if case == "outside":
                            (base.parent / "outside").write_text("not in this run")
                            stages["lean"] = "../outside"
                        if case == "empty":
                            (base / "lean.log").write_text("")
                        if case == "duplicate":
                            stages["lean"] = stages["native"]
                        if case == "missing":
                            del stages["lean"]
                        (base / "manifest.json").write_text(json.dumps({
                            "complete": True, "failures": [], "stages": stages,
                            "skipped": ["native"] if case == "skip" else [],
                        }))
                        if case == "rewrite":
                            future = (base / "manifest.json").stat().st_mtime_ns + 1000000000
                            os.utime(base / "lean.log", ns=(future, future))
                    fail_at = {"build": 1, "exit": 2, "regression": 3}.get(case)
                    return subprocess.CompletedProcess(command, int(len(calls) == fail_at))

                output = io.StringIO()
                with patch("subprocess.run", run), patch("raven_output._home", return_value=target), contextlib.redirect_stdout(output):
                    runpy.run_path(str(verify), run_name="__main__")
                gate = json.loads(output.getvalue())
                expected = [['mise', 'run', 'build:raven'], ['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/pass/check.py'], ['mise', 'run', 'verify:pixel-buffer']]
                limit = 1 if case == "build" else 3 if case in ("valid", "external_root", "regression") else 2
                if gate["passed"] is not (case in ("valid", "external_root")) or calls != expected[:limit]:
                    raise AssertionError((case, calls, gate))
                print(case, gate["passed"])
        finally:
            os.chdir(previous)


if __name__ == "__main__":
    main()
