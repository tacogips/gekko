"""Keep Raven's shared .raven/runner_replay binary stable through ITF replay."""
import fcntl
import os
from pathlib import Path
import sys

# The pinned CLI derives the executable from the package basename. All
# model drivers are called replay, and mise runs the suites concurrently.
# Keep the lock across exec so signals and exit codes reach Raven directly.
with Path(".raven/runner_replay.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    os.set_inheritable(lock.fileno(), True)
    os.environ["RAVEN_RUNNER"] = sys.argv[1]
    os.execv(".raven/raven", ["raven", "quint", "test", *sys.argv[2:]])
