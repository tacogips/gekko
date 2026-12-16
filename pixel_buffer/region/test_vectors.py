"""Negative controls for the full-key comparison and compiled input decoder."""
from pathlib import Path
import sys
import subprocess
import unittest

from check_vectors import BASE, READY, U64, compare, keys, parse


class VerdictTests(unittest.TestCase):
    def test_unique_input_inventory(self):
        rows = keys()
        self.assertEqual(len(rows), 7942)
        for row in rows:
            self.assertEqual(len(row.split(" ")), 22)

    def test_invalid_results(self):
        first = " ".join(map(str, BASE + READY))
        second = "2 " + first.split(" ", 1)[1]
        inputs = {first, second}
        values = ["0"] * 34
        row = first + " | " + " ".join(values) + "\n"
        other = second + " | " + " ".join(values) + "\n"
        clean = parse(row + other, inputs)
        compare(clean, parse(other + row, inputs))
        for bad in (row, row + row, row + other + row, row + other[:-1],
                    row + other.replace(" | ", "  | "), row + other[:-1] + " 1\n"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                parse(bad, inputs)
        for index, value in [(8, str(1 << 63)), (12, str(U64+1)), (9, "-3"), (17, "2"),
                             (0, "00"), (1, "+0"), (4, "-0"), (18, "23"), (30, "-1")]:
            wrong = values.copy()
            wrong[index] = value
            with self.subTest(index=index), self.assertRaises(ValueError):
                parse(other + first + " | " + " ".join(wrong) + "\n", inputs)
        for index in range(34):
            wrong = values.copy()
            wrong[index] = "1"
            with self.subTest(index=index), self.assertRaisesRegex(ValueError, f"field {index} expected 0 actual 1"):
                compare(clean, parse(other + first + " | " + " ".join(wrong) + "\n", inputs))


def decoder_controls(exe):
    line = " ".join(map(str, BASE + READY))
    invalid = ["", line, line + "\n" + line + "\n", line+" 1\n", line[2:]+"\n"]
    for index, value in [(0, str(U64+1)), (1, "-1"), (2, str(-(1 << 63)-1)), (5, str(1 << 63)),
                         (10, "256"), (11, "-0"), (12, "1_0"), (13, "01"), (19, str(1 << 32)), (21, "6")]:
        cells = line.split()
        cells[index] = value
        invalid.append(" ".join(cells) + "\n")
    path = exe.with_suffix(".invalid")
    for i, sample in enumerate(invalid):
        path.write_text(sample)
        result = subprocess.run([exe, path], capture_output=True, timeout=30)
        if result.returncode != 3 or result.stderr:
            raise ValueError(f"decoder control {i} exit={result.returncode} stderr={result.stderr!r}")
    print(f"{exe.name} rejected {len(invalid)} malformed tables")


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] != "-v":
        decoder_controls(Path(sys.argv[1]))
    else:
        unittest.main()
