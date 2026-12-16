"""Run against fresh output with python3 -B test_report.py EVIDENCE_DIR."""
from pathlib import Path
import sys
import tempfile

from report import report


def main(root):
    work, times = root/"true.log", root/"false.log"
    result = report(work, times)
    if len(result["scenes"]) != 6:
        raise ValueError("missing scene")
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        bad = Path(tmp)/"bad.log"
        for stream, prefix, index, value in [
            (work, "work Direct 16 true", 4, "33"),
            (work, "work Copy 4 false", 6, "0"),
            (times, "frame Direct 1 0 0", 5, "true"),
            (times, "frame Direct 4 0 1", 7, "0"),
            (times, "frame Copy 16 99 1", 14, "nan"),
            (times, "match Copy 1 ", 5, "0"),
            (times, "done", 0, "truncated"),
        ]:
            rows = stream.read_text().splitlines()
            pos, = [i for i, row in enumerate(rows) if row.startswith(prefix)]
            fields = rows[pos].split()
            fields[index] = value
            rows[pos] = " ".join(fields)
            bad.write_text("\n".join(rows)+"\n")
            try:
                report(bad, times) if stream == work else report(work, bad)
            except ValueError:
                continue
            raise ValueError(f"accepted corrupted {prefix}")
    report(work, times)
    print("baseline, 7 rejected mutations and restored baseline passed")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
