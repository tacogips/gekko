"""Validate the two benchmark streams before reporting paired times in ms."""
import json
import math
from pathlib import Path
from statistics import median
import sys


def check(condition, detail):
    if not condition:
        raise ValueError(detail)


def parse(path, accounting):
    lines = iter(Path(path).read_text().splitlines())
    header = next(lines).split(maxsplit=4)
    check(len(header) == 5 and header[:4] == ["device", str(accounting).lower(), "1920", "1080"], header)
    scenes = {}
    last = 0
    for source in ("Direct", "Copy"):
        for side in (1, 2, 4):
            n = side * side
            if accounting:
                for arm, count in [("false", 2*n+1), ("true", 1)]:
                    uploads = n if source == "Copy" else 0
                    work = next(lines)
                    size = 4*1920*1080 if uploads else 0
                    check(work == f"work {source} {n} {arm} {count} {n} {uploads} {n+1} "
                          f"{32*(n+1)} {size} {uploads} {uploads}", work)
            match = next(lines)
            check(match == f"match {source} {n} {1920//side} {1080//side} 2073600", match)
            pairs = []
            for i in range(-10, 100):
                kind = "warmup" if i < 0 else "frame"
                pair = {}
                for slot in (0, 1):
                    scoped = bool((i + slot) % 2)
                    row = next(lines).split()
                    check(len(row) == 16 and row[:6] == [
                        kind, source, str(n), str(i), str(slot), str(scoped).lower()], row)
                    ts = list(map(int, row[6:13]))
                    check(last <= ts[0] and all(x < y for x, y in zip(ts, ts[1:])), row)
                    last = ts[-1]
                    check(row[13] in ("true", "false"), row)
                    a, b = map(float, row[14:])
                    check(math.isfinite(a) and math.isfinite(b), row)
                    metrics = {k: (ts[y]-ts[x])/1e6 for k, x, y in (
                        ("frame", 0, 6), ("begin", 0, 1), ("cleanup", 5, 6), ("acquire", 1, 2), ("encode", 2, 3),
                        ("commit_wait", 3, 5), ("commit", 3, 4), ("wait", 4, 5))}
                    if row[13] == "true":
                        check(0 < a < b, row)
                        metrics["gpu"] = (b-a)*1000
                    pair[scoped] = metrics
                if i >= 0:
                    pairs.append(pair)
            # Only measured pairs with two valid intervals can contribute
            # to GPU deltas. Require evidence for each submission order.
            if not accounting:
                for offset, order in enumerate(("AB", "BA")):
                    check(any("gpu" in p[False] and "gpu" in p[True]
                              for p in pairs[offset::2]),
                          f"{source}-{n} missing paired GPU intervals for {order}")
            if accounting:
                audit = next(lines)
                check(audit == f"audit {source} {n} 220 0 0 0 0", audit)
            scenes[f"{source}-{n}"] = pairs
    check(next(lines) == "done" and next(lines, None) is None, "invalid trailer")
    return header[4], scenes


def stats(values):
    v = sorted(values)
    if not v:
        return {"n": 0}
    m = median(v)
    return dict(n=len(v), p50=m, p95=v[math.ceil(.95*len(v))-1],
                p99=v[math.ceil(.99*len(v))-1], mad=median(abs(x-m) for x in v))


def report(accounting, timing):
    name, _ = parse(accounting, True)
    device, scenes = parse(timing, False)
    check(name == device, "device mismatch")
    result = {}
    for scene, pairs in scenes.items():
        out = result[scene] = {}
        for key in ("frame", "begin", "cleanup", "acquire", "encode", "commit_wait", "commit", "wait", "gpu"):
            arm = [stats([p[k][key] for p in pairs if key in p[k]]) for k in (False, True)]
            groups = [[p[True][key]-p[False][key] for p in pairs[i::2]
                       if key in p[True] and key in p[False]] for i in (0, 1)]
            delta = sorted(groups[0]+groups[1])
            out[key] = dict(separate=arm[0], scoped=arm[1], delta=stats(delta),
                            AB=stats(groups[0]), BA=stats(groups[1]))
        # Conservative two-sided median sign interval for 100 independent pairs.
        # Timing autocorrelation and concurrent system load still require replication.
        f = out["frame"]
        # Select whole frames by the same nearest rank as stats. GPU time
        # can overlap CPU stages and is not an additive residual.
        for arm, label in ((False, "separate"), (True, "scoped")):
            ranked = sorted(enumerate(pairs), key=lambda item: item[1][arm]["frame"])
            # Keep the entire tail with its paired control. The slowest
            # acquire, wait and GPU intervals can be on different frames.
            first = math.ceil(.95 * len(ranked))
            tail = []
            for index, pair in ranked[first-1:]:
                sample = {"pair": index, "order": "BA" if index % 2 else "AB",
                          "metrics": pair[arm], "counterpart": pair[not arm]}
                tail.append(sample)
            f[label]["tail_from_p95"] = tail
            f[label]["p95_sample"] = tail[0]
            f[label]["p99_sample"] = tail[math.ceil(.99 * len(ranked)) - first]
        diffs = sorted(p[True]["frame"]-p[False]["frame"] for p in pairs)
        f["median_interval"] = [diffs[39], diffs[60]]
        f["candidate_for_replication"] = (diffs[60] < 0 and f["AB"]["p50"] < 0
            and f["BA"]["p50"] < 0 and all(f["scoped"][k] <= f["separate"][k]
                                          for k in ("p95", "p99")))
    return dict(device=device, units="ms", scenes=result)


if __name__ == "__main__":
    print(json.dumps(report(*sys.argv[1:]), indent=2, allow_nan=False))
