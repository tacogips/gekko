"""Backdrop controls: independent vectors, 1x/2x capture, corrupted replay,
directed runs, and isolated alpha/ownership mutations.

Every mutating check requires a passing original, the expected failure at
the target assertion, and a passing restored original. Logs are kept in
the evidence directory given as argv[1]. Prints BACKDROP_CONTROLS_OK alone
on stdout only when everything succeeded.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
PKG = "window/backdrop"
EVIDENCE = Path(sys.argv[1]).resolve()
EVIDENCE.mkdir(parents=True, exist_ok=True)
LOG = (EVIDENCE / "controls.log").open("w")
FAILURES = []


def note(msg):
    print(msg, file=LOG, flush=True)
    print(msg, file=sys.stderr, flush=True)


def run(name, command, timeout=900):
    env = {**os.environ, "MISE_JOBS": "1", "MTL_DEBUG_LAYER": "1",
           "TMPDIR": str(EVIDENCE / "tmp"), "TMP": str(EVIDENCE / "tmp"), "TEMP": str(EVIDENCE / "tmp")}
    (EVIDENCE / "tmp").mkdir(exist_ok=True)
    note("$ " + " ".join(command))
    try:
        r = subprocess.run(["mise", "exec", "--", *command], text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           env=env, timeout=timeout, cwd=ROOT)
        out = r.stdout or ""
        rc = r.returncode
    except subprocess.TimeoutExpired as exc:
        out = (exc.stdout or b"").decode(errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
        rc = -1
        note(f"TIMEOUT {name}")
    (EVIDENCE / f"{name}.log").write_text(out)
    note(f"{name}: exit {rc}")
    return rc, out


def check(cond, what):
    if not cond:
        FAILURES.append(what)
        note("FAIL " + what)
    return cond


def backdrop_test(name):
    return run(name, ["odin", "test", PKG, "-vet", "-o:none",
                      "-define:ODIN_TEST_RANDOM_SEED=12345",
                      "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                      f"-out:{EVIDENCE / (name + '-bin')}"])


def window_test(name):
    return run(name, ["odin", "test", "window", "-vet", "-o:none",
                      "-define:ODIN_TEST_THREADS=1",
                      "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                      f"-out:{EVIDENCE / (name + '-bin')}"])


def rel_import(frm_dir, target):
    return os.path.relpath(ROOT / target, frm_dir).replace(os.sep, "/")


def vectors_and_capture():
    prog_dir = EVIDENCE / "vectors"
    prog_dir.mkdir(exist_ok=True)
    bd = rel_import(prog_dir, PKG)
    paint = rel_import(prog_dir, "scene_paint")
    ui = rel_import(prog_dir, "ui")
    src = f'''package main

import "core:fmt"
import "core:os"
import bd "{bd}"
import paint "{paint}"
import ui "{ui}"

main :: proc() {{
    cases := [][5]u64{{
        {{1, 0, 0, 0, 0}}, {{1, 1, 1, 1, 1}}, {{2, 1, 1, 1, 1}}, {{4, 3, 2, 1, 3}},
        {{16, 12, 8, 4, 14}}, {{255, 200, 128, 60, 35}}, {{256, 256, 256, 0, 0}},
        {{256, 0, 0, 255, 256}}, {{100, 90, 50, 24, 35}}, {{7, 5, 3, 6, 2}},
    }}
    for c in cases {{
        d, ch, a, k, b := c[0], c[1], c[2], c[3], c[4]
        alpha_n, chan_n, ok := bd.blend_bounded(d, ch, a, k, b)
        ab := bd.byte_round(alpha_n, d * d)
        cb := bd.byte_round(chan_n, d * d * d)
        fmt.printfln("VEC %d %d %d %d %d %d %d %v", d, ch, a, k, b, ab, cb, ok)
    }}
    w: ui.Window
    ui.window_init(&w)
    defer ui.window_close(&w)
    if ui.begin_frame(&w, {{0, 0, 200, 120}}) != .None {{os.exit(1)}}
    if ui.add_decoration(&w, {{20, 20, 160, 80}}, .Ordinary, {{0.16, 0.22, 0.30, 1}}) != .None {{os.exit(1)}}
    if ui.add_decoration(&w, {{60, 40, 80, 40}}, .Ordinary, {{0.9, 0.4, 0.1, 0.5}}) != .None {{os.exit(1)}}
    if _, err := ui.commit_frame(&w); err != .None {{os.exit(1)}}
    p: paint.Painter
    if paint.init(&p, {{max_quads = 64, max_labels = 0}}) != .None {{os.exit(1)}}
    defer paint.destroy(&p)
    gen := u64(0)
    for scale in ([2]f64{{1, 2}}) {{
        gen += 1
        img, e := paint.capture(&p, {{scene = &w, generation = gen, width = 200, height = 120, scale = scale, clear = {{0.12, 0.18, 0.24, 0.35}}}})
        if e != .None {{os.exit(1)}}
        idx :: proc(img: paint.Pixels, x, y: int) -> int {{ return y * img.stride + 4 * x }}
        // Clear-only corner, opaque panel, translucent quad interior.
        for pt in ([3][2]int{{{{2, 2}}, {{30, 30}}, {{80, 50}}}}) {{
            x := int(f64(pt[0]) * scale)
            y := int(f64(pt[1]) * scale)
            i := idx(img, x, y)
            fmt.printfln("SAMPLE %v %d %d %d %d %d %d", scale, x, y, img.data[i], img.data[i + 1], img.data[i + 2], img.data[i + 3])
        }}
        paint.release(&img)
    }}
}}
'''
    (prog_dir / "main.odin").write_text(src)
    rc, out = run("vectors", ["odin", "run", str(prog_dir), "-vet", "-o:none",
                              f"-out:{EVIDENCE / 'vectors-bin'}"])
    check(rc == 0, "vectors program runs")
    if rc != 0:
        return
    # Independent exact oracle for the rational vectors.
    def byte_round(num, den):
        return (255 * num + den // 2) // den
    seen = 0
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0] == "VEC":
            d, c, a, k, b, ab, cb = (int(x) for x in parts[1:8])
            alpha_n = a * d + (d - a) * b
            chan_n = c * a * d + (d - a) * k * b
            check(ab == byte_round(alpha_n, d * d), f"vector alpha d={d} c={c} a={a} k={k} b={b}")
            check(cb == byte_round(chan_n, d * d * d), f"vector channel d={d} c={c} a={a} k={k} b={b}")
            seen += 1
    check(seen >= 10, "all vectors printed")
    # 1x/2x capture samples within one code of the float oracle.
    def premul_byte(chan, alpha):
        return int(255 * chan * alpha + 0.5)
    clear = (0.12, 0.18, 0.24, 0.35)
    panel = (0.16, 0.22, 0.30, 1.0)
    quad = (0.9, 0.4, 0.1, 0.5)
    expected = {}
    bg = tuple(c * a for c, a in zip(clear[:3], [clear[3]] * 3))
    expected[(2, 2)] = tuple(premul_byte(c, 1) for c in bg) + (premul_byte(clear[3], 1),)
    expected[(30, 30)] = tuple(premul_byte(c, 1) for c in panel[:3]) + (255,)
    panel_bg = tuple(c * a for c, a in zip(panel[:3], [panel[3]] * 3))
    over = tuple(q * qa + bgc * (1 - qa) for q, bgc, qa in zip(quad[:3], panel_bg, [quad[3]] * 3))
    oa = quad[3] + panel[3] * (1 - quad[3])
    expected[(80, 50)] = tuple(premul_byte(c / oa, oa) if oa else 0 for c in over) + (premul_byte(oa, 1),)
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0] == "SAMPLE":
            scale = float(parts[1])
            x, y = int(parts[2]), int(parts[3])
            got = tuple(int(v) for v in parts[4:8])  # BGRA
            pt = (int(x / scale), int(y / scale))
            exp_rgb = expected[pt]
            exp_bgra = (exp_rgb[2], exp_rgb[1], exp_rgb[0], exp_rgb[3])
            ok = all(abs(g - e) <= 1 for g, e in zip(got, exp_bgra))
            check(ok, f"capture sample scale={scale} pt={pt} got={got} want~{exp_bgra}")


def corrupted_replay():
    replay_bin = EVIDENCE / "replay-bin"
    rc, _ = run("replay-build", ["odin", "build", PKG + "/replay", "-vet", "-o:none",
                                 f"-out:{replay_bin}"])
    check(rc == 0, "replay builds")
    if rc != 0:
        return
    rc, out = run("replay-directed", [str(replay_bin), "--directed"])
    check(rc == 0 and "directed" in out, "directed runs pass")
    rc, out = run("replay-negative", [str(replay_bin), "--negative"])
    check(rc == 0 and "negative test" in out, "negative replay self-test passes")
    rc, out = run("quint-simulate-1", [".raven/raven", "quint", "simulate",
                                      PKG + "/appearance.qnt", "safe", "1", "60", "12345"])
    m = re.search(r"ITF directory (\S+)", out)
    check(rc == 0 and m, "one trace generated")
    if not m:
        return
    traces = sorted(Path(m.group(1)).glob("*.itf.json"))
    check(len(traces) == 1, "exactly one trace file")
    if not traces:
        return
    rc, _ = run("replay-original", [str(replay_bin), str(traces[0])])
    check(rc == 0, "original trace replays")
    data = json.loads(traces[0].read_text())
    corrupted = False
    for row in data["states"]:
        if row.get("op") == "take":
            fx = row["fx"]
            if isinstance(fx, dict):
                fx["#bigint"] = str(int(fx["#bigint"]) + 1)
            else:
                row["fx"] = fx + 1
            corrupted = True
            break
    check(corrupted, "found a take row to corrupt")
    bad = EVIDENCE / "corrupted.itf.json"
    bad.write_text(json.dumps(data))
    rc, out = run("replay-corrupted", [str(replay_bin), str(bad)])
    check(rc != 0, "corrupted replay rejected")


def mutation(name, path, old, new, baseline, needle):
    target = ROOT / path
    original = target.read_bytes()
    text = original.decode()
    if text.count(old) != 1:
        check(False, f"{name}: mutation anchor present exactly once")
        return
    try:
        target.write_text(text.replace(old, new, 1))
        rc, out = run(name + "-mutated", baseline)
        check(rc != 0, f"{name}: mutated tree fails")
        check((needle in out) or ("FAILED" in out and needle.split("_")[0] in out),
              f"{name}: failure at target assertion ({needle})")
    finally:
        target.write_bytes(original)
    rc, _ = run(name + "-restored", baseline)
    check(rc == 0, f"{name}: restored tree passes")


def main():
    try:
        rc, out = backdrop_test("baseline-backdrop")
        check(rc == 0 and "All tests were successful" in out, "baseline backdrop tests pass")
        rc, out = window_test("baseline-window")
        check(rc == 0 and "All tests were successful" in out, "baseline window tests pass")
        vectors_and_capture()
        corrupted_replay()
        mutation("alpha-mutation", PKG + "/backdrop.odin",
                 "return a * d + (d - a) * b", "return a * d",
                 ["odin", "test", PKG, "-vet", "-o:none",
                  "-define:ODIN_TEST_RANDOM_SEED=12345",
                  f"-out:{EVIDENCE / 'alpha-mut-bin'}"],
                 "arithmetic_bounds_and_bytes")
        mutation("ownership-mutation", PKG + "/backdrop.odin",
                 "case .Blurred:\n\t\treturn 7", "case .Blurred:\n\t\treturn 6",
                 ["odin", "test", PKG, "-vet", "-o:none",
                  "-define:ODIN_TEST_RANDOM_SEED=12345",
                  f"-out:{EVIDENCE / 'own-mut-bin'}"],
                 "setup_plans_and_snapshot")
        mutation("protocol-mutation", "window/classes.odin",
                 "if !class_addProtocol(c, rawptr(protos[i])) {", "if class_addProtocol(c, rawptr(protos[i])) {",
                 ["odin", "test", "window", "-vet", "-o:none",
                  "-define:ODIN_TEST_THREADS=1",
                  f"-out:{EVIDENCE / 'proto-mut-bin'}"],
                 "backdrop_alpha_text_client_class_ime_round_trip")
        mutation("snapshot-gate-mutation", PKG + "/backdrop.odin",
                 "if held_count == setup_count(candidate.surface) && delegates_ok",
                 "if delegates_ok",
                 ["odin", "test", PKG, "-vet", "-o:none",
                  "-define:ODIN_TEST_RANDOM_SEED=12345",
                  f"-out:{EVIDENCE / 'snap-mut-bin'}"],
                 "snapshot_gate_counterexamples")
        mutation("blend-rejection-mutation", PKG + "/backdrop.odin",
                 "|| a > d || k > d", "|| k > d",
                 ["odin", "test", PKG, "-vet", "-o:none",
                  "-define:ODIN_TEST_RANDOM_SEED=12345",
                  f"-out:{EVIDENCE / 'blend-mut-bin'}"],
                 "blend_rejection_counterexamples")
        mutation("byte-round-mutation", PKG + "/backdrop.odin",
                 "return (255 * num + den / 2) / den",
                 "return (255 * num + (den - 1) / 2) / den",
                 ["odin", "test", PKG, "-vet", "-o:none",
                  "-define:ODIN_TEST_RANDOM_SEED=12345",
                  f"-out:{EVIDENCE / 'byte-mut-bin'}"],
                 "byte_oracle_ties_and_bounds")
    except Exception as exc:  # keep logs, report failure below
        FAILURES.append(f"exception: {exc!r}")
        note(f"exception: {exc!r}")
    LOG.flush()
    if FAILURES:
        note("BACKDROP_CONTROLS FAILED: " + "; ".join(FAILURES))
        LOG.close()
        return 1
    LOG.close()
    print("BACKDROP_CONTROLS_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
