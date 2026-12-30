"""Run isolated checks for the Raven output migration."""
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import raven_output


def main():
    evidence = raven_output.fresh("raven-output-check.")
    log = evidence / "test.log"
    print(f"complete log: {log}", flush=True)
    with log.open("w") as output:
        result = subprocess.run(
            [sys.executable, "-B", str(Path(__file__).with_name("test_output.py")), "-v"],
            env={**os.environ, "GEKKO_RAVEN_OUTPUT_TEST": str(evidence)},
            stdout=output, stderr=subprocess.STDOUT, timeout=1800,
        )
        print(f"exit={result.returncode}", file=output)
    print(log.read_text(), end="")
    return result.returncode


if __name__ == "__main__":
    sys.exit(main())
