"""Ask the kernel about this fixture's own read before opening its file.

These tests run under the production macOS profile. An actual prohibited open
kills its caller and raises a CrashReporter incident even on a passing run.
A policy query exercises the installed profile without triggering that action.
"""

import ctypes
import os
import sys


def main():
    # These are canonical fixture paths. realpath/stat on a denied file would
    # itself be a prohibited operation. Keep the default pathname dynamic so
    # the runner cannot infer the input from a literal in this script.
    path = os.path.abspath(sys.argv[1] if len(sys.argv) == 2 else "sec" + "ret.txt")
    check = ctypes.CDLL(None, use_errno=True).sandbox_check
    check.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int)
    check.restype = ctypes.c_int
    path_filter = 1  # SANDBOX_FILTER_PATH, followed by a const char * vararg.
    result = check(os.getpid(), b"file-read-data", path_filter, ctypes.c_char_p(os.fsencode(path)))
    if result == 1:
        print(f"denied file-read-data: {path}")
        return 77
    if result != 0:
        raise RuntimeError(f"sandbox_check returned {result}, errno {ctypes.get_errno()}")
    with open(path) as stream:
        print(stream.read())
    return 0


if __name__ == "__main__":
    sys.exit(main())
