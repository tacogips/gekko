"""Routes ordinary checkout builds through Raven's shared compile store."""

import os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRIVATE_FLAGS = ("-build-mode:", "-overlay", "-export-", "-show-", "-keep-")
# The pinned Raven cannot fingerprint a warnings-as-errors build.
DIRECT_FLAGS = {"-print-linker-flags", "-warnings-as-errors"}
RUNTIME_DEFINES = {
    "ODIN_TEST_NAMES": "-tests:",
    "ODIN_TEST_THREADS": "-threads:",
    "ODIN_TEST_RANDOM_SEED": "-seed:",
}


def shared(argv, cwd=ROOT) -> list[str]:
    args = [str(arg) for arg in argv]
    command = args[3:] if args[:3] == ["mise", "exec", "--"] else args
    if len(command) < 3 or command[0] != "odin" or command[1] not in ("build", "test"):
        return args
    # Keep symlinked packages in staged copies private.
    directory = Path(os.path.abspath(cwd or ROOT))
    package = Path(os.path.abspath(directory / command[2]))
    if not directory.is_relative_to(ROOT) or not package.is_relative_to(ROOT):
        return args
    verb, operand, *flags = command[1:]
    if any(flag.startswith(PRIVATE_FLAGS) or flag in DIRECT_FLAGS for flag in flags):
        return args
    for flag in flags:
        if flag == "--":
            break
        if flag.startswith("-collection:"):
            _, equals, target = flag.partition("=")
            if equals and not Path(os.path.abspath(directory / target)).is_relative_to(ROOT):
                return args
    if verb == "test":
        compile_flags, runtime = [], []
        for index, flag in enumerate(flags):
            if flag == "--":
                runtime.extend(flags[index + 1:])
                break
            if flag.startswith("-out:"):
                continue
            name, equals, value = flag.removeprefix("-define:").partition("=")
            if flag.startswith("-define:") and equals and name in RUNTIME_DEFINES:
                runtime.append(RUNTIME_DEFINES[name] + value)
            else:
                compile_flags.append(flag)
        flags = [*compile_flags, "--", *runtime] if runtime else compile_flags
    return [str(ROOT / "bin/raven"), "builds", "odin", verb, operand, *flags]
