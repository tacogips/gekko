"""Execute all checks and validate only evidence created by this invocation."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "scripts"))
import raven_output


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate field " + key)
        result[key] = value
    return result


root = Path(__file__).resolve().parents[3]
os.chdir(root)
name = Path(__file__).parent.name
setup = subprocess.run(["mise", "run", "builds:prepare"], env=dict(os.environ, MISE_JOBS="1"),
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
if setup.returncode:
    print(json.dumps(dict(passed=False, error=setup.stdout)))
    raise SystemExit(1)
base = raven_output._home(root)
log = base / (name + "-check.log")
commands = [['mise', 'run', 'build:raven'], ['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/pass/check.py']]
regression = ['mise', 'run', 'verify:pixel-buffer']
groups = set("lean vectors quint replay debug speed deps native mutations benchmark".split())
passed = False
with log.open("w") as out:
    try:
        for index, command in enumerate(commands):
            env = dict(os.environ, MISE_JOBS="1")
            if index == len(commands) - 1:
                evidence = Path(tempfile.mkdtemp(prefix=name + ".", dir=base))
                start = time.time_ns()
                env["GEKKO_PASS_EVIDENCE"] = str(evidence)
                print("evidence", evidence, file=out)
            print(command, file=out, flush=True)
            status = subprocess.run(command, env=env, stdout=out, stderr=subprocess.STDOUT, timeout=18000 if index else 8200).returncode
            print("exit", status, file=out, flush=True)
            if status:
                break
        else:
            manifest = evidence / "manifest.json"
            if manifest.is_symlink() or not manifest.is_file():
                raise ValueError("missing fresh manifest")
            meta = manifest.stat()
            if evidence.is_symlink() or meta.st_nlink != 1 or meta.st_mtime_ns < start:
                raise ValueError("aliased or old manifest")
            report = json.loads(manifest.read_text(), object_pairs_hook=unique)
            if report["complete"] is not True or report["failures"] != [] or report["skipped"] != []:
                raise ValueError("incomplete verification")
            stages = report["stages"]
            if not isinstance(stages, dict) or set(stages) != groups:
                raise ValueError("missing stage evidence")
            seen = {manifest.stat().st_ino}
            for key, relative in stages.items():
                if not isinstance(relative, str) or any(part in ("", ".", "..") for part in relative.split("/")):
                    raise ValueError("invalid evidence name")
                path = evidence
                for part in Path(relative).parts:
                    path /= part
                    if path.is_symlink():
                        raise ValueError("symlink in evidence path")
                if Path(relative).is_absolute() or not path.resolve().is_relative_to(evidence) or path.is_symlink() or not path.is_file():
                    raise ValueError("invalid path for " + key)
                info = path.stat()
                if info.st_nlink != 1 or not start <= info.st_mtime_ns <= meta.st_mtime_ns:
                    raise ValueError("aliased or stale log " + key)
                if not info.st_size or info.st_ino in seen:
                    raise ValueError("empty or duplicate evidence for " + key)
                seen.add(info.st_ino)
            # Do not spend a full native regression run on incomplete feature work.
            print(regression, file=out, flush=True)
            status = subprocess.run(regression, env=dict(os.environ, MISE_JOBS="1"),
                                    stdout=out, stderr=subprocess.STDOUT, timeout=8200).returncode
            print("exit", status, file=out, flush=True)
            passed = status == 0
    except (OSError, ValueError, TypeError, KeyError, subprocess.TimeoutExpired) as error:
        print(error, file=out)
print(json.dumps(dict(passed=passed, log=str(log))))
