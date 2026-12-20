"""Prepare the isolated, signed test bundle for a scene smoke invocation.

The caller owns the listener, secrets, deadline and evidence directory. No
configuration value is passed to LaunchServices on its command line.
"""
import plistlib
import math
import os
import shutil
import struct
import subprocess
from smoke_handshake import native_clock
from pathlib import Path

CONFIG = struct.Struct('!H32s32sd')
PREPARATION_SECONDS = 20


class BundleError(RuntimeError):
    pass


def prepare(root, smoke, supervisor_source, port, hello, ack, cutoff, *, run=subprocess.run,
            clock=native_clock):
    started = clock()
    if not 1 <= port <= 65535 or len(hello) != 32 or len(ack) != 32:
        raise BundleError('invalid launch configuration')
    if not math.isfinite(cutoff) or cutoff <= started:
        raise BundleError('expired launch configuration')
    root, smoke, supervisor_source = map(Path, (root, smoke, supervisor_source))
    app = root / 'SceneCheck.app'
    macos = app / 'Contents' / 'MacOS'
    macos.mkdir(parents=True, exist_ok=False)
    contents = macos.parent
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleName': 'SceneCheck', 'CFBundleExecutable': 'SceneCheck',
        'CFBundleIdentifier': 'org.gekko.SceneCheck', 'CFBundleVersion': '1',
        'CFBundlePackageType': 'APPL', 'LSUIElement': True,
    }))
    # Files immediately under Contents are treated as nested code by codesign.
    resources = contents / 'Resources'
    resources.mkdir(mode=0o700)
    config = resources / 'config'
    fd = os.open(config, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(CONFIG.pack(port, hello, ack, cutoff))
    nested = macos / 'smoke'
    shutil.copyfile(smoke, nested)
    nested.chmod(0o700)

    build_env = {'PATH': '/usr/bin:/bin', 'LANG': 'C'}
    for key in ('TMPDIR', 'TMP', 'TEMP'):
        if key in os.environ:
            build_env[key] = os.environ[key]

    def command(argv):
        remaining = min(started + PREPARATION_SECONDS, cutoff) - clock()
        if remaining <= 0:
            raise BundleError('bundle preparation deadline exceeded')
        try:
            run(argv, check=True, timeout=remaining, stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd='/',
                env=build_env)
        except (OSError, subprocess.SubprocessError) as exc:
            raise BundleError('bundle preparation command failed') from exc
        if clock() >= min(started + PREPARATION_SECONDS, cutoff):
            raise BundleError('bundle preparation deadline exceeded')

    command(['/usr/bin/cc', '-std=c11', '-O2', '-o', str(macos / 'SceneCheck'),
             str(supervisor_source)])
    command(['/usr/bin/codesign', '--force', '--sign', '-', str(nested)])
    command(['/usr/bin/codesign', '--force', '--sign', '-', str(app)])
    command(['/usr/bin/codesign', '--verify', '--strict', str(nested)])
    command(['/usr/bin/codesign', '--verify', '--strict', str(app)])
    return app
