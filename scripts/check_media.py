"""Run the same proof and native gates inside mise without changing Riela's stamps."""
import argparse
import os
from pathlib import Path
import runpy
import tempfile

from raven_workflow import active_home


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("workflow", choices=("projected-pass", "window-retirement", "window-backdrop", "copy-stalls",
                                             "window-fixture", "caret-boundaries"))
    name = parser.parse_args().workflow
    root = Path(__file__).resolve().parents[1]
    os.chdir(root)
    # build:raven is a mise dependency. Never rebuild the binary in parallel
    # with a verifier that may already be running it.
    base = Path(tempfile.mkdtemp(prefix=name + "-suite.", dir=active_home()))
    print(f"Evidence {base}", flush=True)
    verify = runpy.run_path(str(root / ".riela/workflows" / name / "verify.py"))["verify"]
    # The command-line Riela adapter reports failures in JSON for routing.
    # Call its underlying checks directly so exceptions fail mise.
    for stage in ("prove", "verify"):
        path = base / (stage + ".log")
        print(path, flush=True)
        with path.open("w") as log:
            try:
                verify(base, log, stage == "prove")
            except Exception as error:
                print("FAIL", error, file=log)
                raise


if __name__ == "__main__":
    main()
