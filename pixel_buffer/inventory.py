"""The functional tests of a pixel_buffer test package, read from its sources.

`test_benchmark_*` procedures are separate entry points that the benchmark stages select by
name. An ordinary run selects exactly the other names, so no count is written down anywhere.
"""
import re

BENCHMARK_PREFIX = "test_benchmark_"
DECLARATION = re.compile(r"^@\(test\)[ \t]*\n(\w+)[ \t]*::", re.M)


def functional_tests(root, package):
    """(Odin package name, names) of `package` under `root`. Refuses a declaration it cannot
    read, so no test can leave the selection unnoticed."""
    names, odin = [], set()
    for path in sorted((root / package).glob("*_test.odin")):
        text = path.read_text()
        found = DECLARATION.findall(text)
        if len(found) != len(re.findall(r"^@\(test", text, re.M)):
            raise ValueError(f"{path}: cannot list the tests")
        names += [n for n in found if not n.startswith(BENCHMARK_PREFIX)]
        odin.update(re.findall(r"^package (\w+)", text, re.M))
    if not names or len(odin) != 1 or len(set(names)) != len(names):
        raise ValueError(f"{package}: no unambiguous functional tests")
    return odin.pop(), names


def selection(odin, names):
    """The runtime argument that runs exactly `names` of the test binary of package `odin`."""
    return "-tests:" + ",".join(f"{odin}.{name}" for name in names)


# Lines only a benchmark body prints: the first word of every record of benchmark_test.odin.
BENCHMARK_OUTPUT = re.compile(
    r"^(?:ALLOC|AUDIT|BENCH|COUNTS|HARDWARE|PARITY|REGION|ROUND|SAMPLES|OPT_[A-Z_]+) ", re.M)

# The whole line the Odin runner ends a passing run with.
COMPLETION = re.compile(r"^Finished (\d+) tests? in .* (?:All tests were|The test was) successful\.$", re.M)


def completed(text, names):
    """Exactly one completion line, for the whole selection."""
    return COMPLETION.findall(text) == [str(len(names))]
