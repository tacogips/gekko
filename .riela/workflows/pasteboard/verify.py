from pathlib import Path
import json
import os
import subprocess

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

# The CLI runs command nodes from the project root. Never read a prior verdict.
root = Path(__file__).resolve().parents[3]
os.chdir(root)
log = (raven_output.home() / "pasteboard-check.log")
commands = [
    ["exec", "--", "odin", "test", "pasteboard", "-vet",
     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{raven_output.home() / 'pasteboard-native'}"],
    ["exec", "--", "python", "-B", "pasteboard/check.py"],
]
passed = False
with log.open("w") as out:
    try:
        for command in commands:
            print("$ mise", *command, file=out, flush=True)
            result = subprocess.run(["mise", *command], stdout=out, stderr=subprocess.STDOUT,
                                    env=dict(os.environ, MISE_JOBS="1"))
            print("exit", result.returncode, file=out, flush=True)
            if result.returncode:
                break
        else:
            passed = True
    except OSError as error:
        print(error, file=out)
print(json.dumps(dict(passed=passed, log=str(log))))
