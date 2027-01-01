"""Sweep a subprocess group owned by a check harness."""

import ctypes
import errno
import os
import platform
import signal
import struct
import sys
import time


# macOS SDK sys/sysctl.h (MIB and struct kinfo_proc) and sys/proc.h
# (embedded extern_proc fields and SZOMB). Same layout on arm64 and x86_64.
_PROC_GROUP_MIB = (1, 14, 2)  # CTL_KERN, KERN_PROC, KERN_PROC_PGRP
_RECORD_SIZE = 648
_STATE_OFFSET = 36
_PID_OFFSET = 40
ZOMBIE = 5
_EXIT_TIMEOUT = 10
_RETRY_INTERVAL = 0.005


def read_members(pgid):
    """Read (pid, process state) pairs for one Darwin process group."""
    if platform.machine() not in ("arm64", "x86_64"):
        raise OSError(f"unsupported kinfo_proc layout on {platform.machine()}")

    sysctl = ctypes.CDLL(None, use_errno=True).sysctl
    sysctl.argtypes = (ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p,
                      ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t)
    sysctl.restype = ctypes.c_int
    mib = (ctypes.c_int * 4)(*_PROC_GROUP_MIB, pgid)
    size = ctypes.c_size_t()
    if sysctl(mib, len(mib), None, ctypes.byref(size), None, 0) != 0:
        raise OSError(ctypes.get_errno(), "sysctl KERN_PROC_PGRP size")

    # Allow for the group growing between the size query and the snapshot.
    data = ctypes.create_string_buffer(size.value + 8 * _RECORD_SIZE)
    size.value = len(data)
    if sysctl(mib, len(mib), data, ctypes.byref(size), None, 0) != 0:
        raise OSError(ctypes.get_errno(), "sysctl KERN_PROC_PGRP read")
    if size.value > len(data) or size.value % _RECORD_SIZE:
        raise OSError(f"invalid KERN_PROC_PGRP byte count: {size.value}")

    return [(struct.unpack_from("=i", data, offset + _PID_OFFSET)[0],
             data[offset + _STATE_OFFSET][0])
            for offset in range(0, size.value, _RECORD_SIZE)]


def sweep_group(pgid):
    """Kill the owned group, allowing time for Darwin members already exiting."""
    original_error = None
    started = None
    while True:
        try:
            os.killpg(pgid, signal.SIGKILL)
            break
        except ProcessLookupError:
            break
        except OSError as error:
            if error.errno != errno.EPERM:
                if started is not None:
                    print(f"group sweep pgid={pgid} waited {time.monotonic() - started:.3f}s",
                          file=sys.stderr, flush=True)
                raise
            if sys.platform != "darwin":
                print(f"group sweep EPERM pgid={pgid}: inspection unavailable on {sys.platform}",
                      file=sys.stderr, flush=True)
                raise
            try:
                members = read_members(pgid)
            except (OSError, AttributeError) as inspection_error:
                if started is None:
                    print(f"group sweep EPERM pgid={pgid}: {inspection_error}",
                          file=sys.stderr, flush=True)
                else:
                    print(f"group sweep pgid={pgid} waited {time.monotonic() - started:.3f}s:"
                          f" {inspection_error}", file=sys.stderr, flush=True)
                raise (original_error or error) from inspection_error
            if original_error is None:
                original_error = error
                print(f"group sweep EPERM pgid={pgid} members (pid, p_stat)={members}",
                      file=sys.stderr, flush=True)
            if all(state == ZOMBIE for _, state in members):
                break
            now = time.monotonic()
            if started is None:
                started = now
            remaining = _EXIT_TIMEOUT - (now - started)
            if remaining <= 0:
                print(f"group sweep pgid={pgid} waited {now - started:.3f}s;"
                      f" members (pid, p_stat)={members}", file=sys.stderr, flush=True)
                raise original_error
            time.sleep(min(_RETRY_INTERVAL, remaining))
    if started is not None:
        print(f"group sweep pgid={pgid} waited {time.monotonic() - started:.3f}s",
              file=sys.stderr, flush=True)
