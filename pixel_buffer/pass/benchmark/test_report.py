"""Run against fresh output with python3 -B test_report.py EVIDENCE_DIR."""
from pathlib import Path
import sys
import tempfile

from report import report


def audit_samples(result, times):
    rows = {}
    for line in times.read_text().splitlines():
        if not line.startswith("frame "):
            continue
        fields = line.split()
        name = fields[1] + "-" + fields[2]
        pair, slot = int(fields[3]), int(fields[4])
        key = name, pair, fields[5]
        ticks = list(map(int, fields[6:13]))
        durations = [(end-start)/1e6 for start,end in zip(ticks,ticks[1:])]
        metrics = dict(zip(("begin","acquire","encode","commit","wait","cleanup"),durations))
        metrics["frame"] = (ticks[-1]-ticks[0])/1e6
        metrics["commit_wait"] = (ticks[5]-ticks[3])/1e6
        if fields[13] == "true":
            metrics["gpu"] = (float(fields[15])-float(fields[14]))*1000
        if key in rows or (slot == 0) != ((pair % 2 == 0) == (fields[5] == "false")):
            raise ValueError("duplicate or reversed timing input")
        rows[key] = metrics
    for name, scene in result["scenes"].items():
        for label, arm, other in (("separate","false","true"),("scoped","true","false")):
            frames = scene["frame"][label]
            ranked = sorted((rows[name,i,arm]["frame"],i) for i in range(100))
            tail = frames["tail_from_p95"]
            if len(tail) != 6:
                raise ValueError("incomplete frame tail")
            for rank, row in enumerate(tail, 95):
                _, i = ranked[rank-1]
                if (row["pair"] != i or row["order"] != ("AB" if i%2 == 0 else "BA")
                        or row["metrics"] != rows[name,i,arm]
                        or row["counterpart"] != rows[name,i,other]):
                    raise ValueError("frame tail lost pair or stage identity")
            for rank in (95,99):
                sample = frames[f"p{rank}_sample"]
                value,i = ranked[rank-1]
                if (frames[f"p{rank}"] != value or sample["pair"] != i
                        or sample["order"] != ("AB" if i%2 == 0 else "BA")
                        or sample["metrics"] != rows[name,i,arm]
                        or sample["counterpart"] != rows[name,i,other]):
                    raise ValueError("tail sample lost pair or stage identity")


def main(root):
    work, times = root/"true.log", root/"false.log"
    result = report(work, times)
    if len(result["scenes"]) != 6:
        raise ValueError("missing scene")
    audit_samples(result, times)
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        bad = Path(tmp)/"bad.log"
        for stream, prefix, index, value in [
            (work, "work Direct 16 true", 4, "33"),
            (work, "work Copy 4 false", 6, "0"),
            (work, "work Direct 1 true", 8, "0"),
            (work, "work Copy 16 true", 9, "0"),
            (work, "work Direct 4 false", 10, "1"),
            (work, "work Direct 4 true", 11, "1"),
            (work, "audit Copy 4 ", 3, "219"),
            (work, "audit Direct 4 ", 4, "1"),
            (work, "audit Direct 1 ", 5, "1"),
            (work, "audit Copy 16 ", 6, "1"),
            (work, "audit Copy 1 ", 7, "1"),
            (times, "warmup Direct 1 -10 0", 5, "true"),
            (work, "warmup Copy 16 -1 1", 3, "0"),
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
        for offset, order in enumerate(("AB", "BA")):
            rows = times.read_text().splitlines()
            for i, row in enumerate(rows):
                if row.startswith("frame Copy 4 "):
                    fields = row.split()
                    if int(fields[3]) % 2 == offset and fields[4] == "0":
                        fields[13:16] = ["false", "0", "0"]
                        rows[i] = " ".join(fields)
            bad.write_text("\n".join(rows)+"\n")
            try:
                report(work, bad)
            except ValueError as exc:
                if str(exc) != f"Copy-4 missing paired GPU intervals for {order}":
                    raise
            else:
                raise ValueError(f"accepted unpaired {order} GPU samples")
    audit_samples(report(work, times), times)
    print("baseline, 20 rejected mutations and restored baseline passed")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
