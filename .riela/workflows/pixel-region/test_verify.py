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
            for case in ("valid", "exit", "stale", "empty", "duplicate", "missing", "skip", "outside"):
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
                    return subprocess.CompletedProcess(command, 1 if case == "exit" and len(calls) == 2 else 0)

                output = io.StringIO()
                with patch("subprocess.run", run), contextlib.redirect_stdout(output):
                    runpy.run_path(str(verify), run_name="__main__")
                gate = json.loads(output.getvalue())
                if gate["passed"] is not (case == "valid") or len(calls) != (2 if case == "exit" else 3):
                    raise AssertionError((case, calls, gate))
                print(case, gate["passed"])
        finally:
            os.chdir(previous)


if __name__ == "__main__":
    main()
