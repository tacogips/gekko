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


def main():
    Path(".raven").mkdir(exist_ok=True)
    source = Path(__file__).resolve()
    with tempfile.TemporaryDirectory(dir=".raven") as directory:
        root = Path(directory).resolve()
        verify = root / ".riela" / "workflows" / source.parent.name / "verify.py"
        verify.parent.mkdir(parents=True)
        shutil.copyfile(source.with_name("verify.py"), verify)
        previous = Path.cwd()
        os.chdir(root)
        try:
            for case in ("valid", "linked", "build", "exit", "regression", "stale", "empty", "duplicate", "missing", "skip", "outside"):
                if case == "linked":
                    target = root / "external builds"
                    (root / ".raven").rename(target)
                    (root / ".raven").symlink_to(target, target_is_directory=True)
                calls = []

                def run(command, *, env, **kwargs):
                    calls.append(command)
                    if "RIELA_VIDEO_EVIDENCE" in env and case != "stale":
                        base = Path(env["RIELA_VIDEO_EVIDENCE"])
                        groups = "lean vectors quint replay debug speed deps native mutations benchmark"
                        stages = {g: g + ".log" for g in groups.split()}
                        for log in stages.values():
                            (base / log).write_text("finished")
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
                    fail_at = {"build": 1, "exit": 2, "regression": 3}.get(case)
                    return subprocess.CompletedProcess(command, int(len(calls) == fail_at))

                output = io.StringIO()
                with patch("subprocess.run", run), contextlib.redirect_stdout(output):
                    runpy.run_path(str(verify), run_name="__main__")
                gate = json.loads(output.getvalue())
                expected = [['mise', 'run', 'build:raven'], ['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/optimization/check.py'], ['mise', 'run', 'verify:pixel-buffer']]
                limit = 1 if case == "build" else 3 if case in ("valid", "linked", "regression") else 2
                if gate["passed"] is not (case in ("valid", "linked")) or calls != expected[:limit]:
                    raise AssertionError((case, calls, gate))
                print(case, gate["passed"])
        finally:
            os.chdir(previous)


if __name__ == "__main__":
    main()
