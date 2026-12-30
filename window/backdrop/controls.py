"""Backdrop controls: independent vectors, 1x/2x capture, corrupted replay,
directed runs, and isolated alpha/ownership mutations.

Every mutating check requires a passing original, the expected failure at
the target assertion, and a passing restored original. Logs are kept in
the evidence directory given as argv[1]. Prints BACKDROP_CONTROLS_OK alone
on stdout only when everything succeeded.

Mutations run on a staged copy of the checkout under the evidence
directory (vendor/ symlinked read-only), never on the original files:
verify.py snapshots inode/ctime of every input and rejects the run if
any input changed during verification, so an in-place mutate/restore
would fail that check even with identical bytes restored.
"""
import json
import os
from pathlib import Path
import re
import shutil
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


STAGE = None


def run(name, command, timeout=900, cwd=None, env_extra=None):
    env = {**os.environ, "MISE_JOBS": "1", "MTL_DEBUG_LAYER": "1",
           "TMPDIR": str(EVIDENCE / "tmp"), "TMP": str(EVIDENCE / "tmp"), "TEMP": str(EVIDENCE / "tmp")}
    if env_extra:
        env.update(env_extra)
    (EVIDENCE / "tmp").mkdir(exist_ok=True)
    note("$ " + " ".join(command))
    try:
        r = subprocess.run(["mise", "exec", "--", *command], text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           env=env, timeout=timeout, cwd=cwd or ROOT)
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


def backdrop_test(name, cwd=None):
    return run(name, ["odin", "test", PKG, "-vet", "-o:none",
                      "-define:ODIN_TEST_RANDOM_SEED=12345",
                      "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                      f"-out:{EVIDENCE / (name + '-bin')}"], cwd=cwd)


def window_test(name, cwd=None):
    return run(name, ["odin", "test", "window", "-vet", "-o:none",
                      "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_INLINE=true",
                      "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                      f"-out:{EVIDENCE / (name + '-bin')}"], cwd=cwd)


def stage_copy():
    """Copy the checkout (excluding Git metadata, the legacy output link and vendor) under EVIDENCE once.

    vendor/ is symlinked to the pinned original and only read through it.
    Mutation checks edit and restore files on this copy, so the original
    inputs keep their inode/ctime for verify.py's unchanged snapshot.
    """
    global STAGE
    dest = EVIDENCE / "tree"
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    for child in ROOT.iterdir():
        if child.name in {".git", ".raven", "vendor", "node_modules", "bin"}:
            continue
        if EVIDENCE.is_relative_to(child.resolve()):
            continue  # evidence lives inside this child; never copy it
        target = dest / child.name
        if child.is_dir() and not child.is_symlink():
            shutil.copytree(child, target, symlinks=True,
                            ignore=shutil.ignore_patterns("*.o", "bin", "__pycache__"))
        elif child.is_file() or child.is_symlink():
            shutil.copy2(child, target, follow_symlinks=False)
    (dest / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    STAGE = dest
    return dest


def rel_import(frm_dir, target):
    return os.path.relpath(ROOT / target, frm_dir).replace(os.sep, "/")


def lean_vectors():
    """Evaluate the audited Lean definitions in a separate driver.

    Copies proofs/Backdrop.lean into the evidence directory, imports it
    from a generated Driver.lean, and prints resolution, refresh,
    ownership-plan, snapshot-gate and rational-arithmetic vectors.
    Returns the parsed LVEC/LRES/LREFR/LSETUP/LSNAP lines.
    """
    lean_dir = EVIDENCE / "leanvec"
    lean_dir.mkdir(exist_ok=True)
    (lean_dir / "Backdrop.lean").write_bytes(
        (ROOT / PKG / "proofs" / "Backdrop.lean").read_bytes())
    surfs = [".solid", ".transparent", ".blurred"]
    bools = ["false", "true"]

    def bs(b):
        return "true" if b else "false"

    lines = [
        "import Backdrop",
        "open Backdrop",
        "def si (s : Surface) : Nat := match s with\n"
        "  | .solid => 0\n  | .transparent => 1\n  | .blurred => 2",
        "def ri (r : Reason) : Nat := match r with\n"
        "  | .normal => 0\n  | .reduced => 1\n  | .unsupported => 2",
        "def ti (t : Token) : Nat := match t with\n"
        "  | .win => 1\n  | .metal => 2\n  | .root => 3\n  | .effect => 4\n"
        "  | .effectParent => 5\n  | .metalParent => 6\n  | .content => 7",
        "def b2i (b : Bool) : Nat := if b then 1 else 0",
        "def snapPub (s : Surface) (held : Nat) (ok : Bool) : Nat :=\n"
        "  match snapshot (resolve s false true) held ok with\n"
        "  | some _ => 1\n  | none => 0",
    ]
    cases = [(1, 0, 0, 0, 0), (1, 1, 1, 1, 1), (2, 1, 1, 1, 1), (4, 3, 2, 1, 3),
             (16, 12, 8, 4, 14), (255, 200, 128, 60, 35), (256, 256, 256, 0, 0),
             (256, 0, 0, 255, 256), (100, 90, 50, 24, 35), (7, 5, 3, 6, 2),
             (8, 4, 4, 2, 4), (8, 2, 4, 2, 4), (8, 6, 4, 4, 4),
             (8, 4, 4, 6, 4), (8, 2, 4, 7, 4), (8, 6, 4, 5, 4)]
    for (d, c, a, k, b) in cases:
        lines.append(
            f'#eval IO.println ("LVEC " ++ toString {d} ++ " " ++ toString {c}'
            f' ++ " " ++ toString {a} ++ " " ++ toString {k} ++ " " ++ toString {b}'
            f' ++ " " ++ toString (premul {c} {a})'
            f' ++ " " ++ toString (over {d} {a} {b})'
            f' ++ " " ++ toString (channel {d} {c} {a} {k} {b})'
            f' ++ " " ++ toString (byte (over {d} {a} {b}) ({d} * {d}))'
            f' ++ " " ++ toString (byte (channel {d} {c} {a} {k} {b}) ({d} * {d} * {d})))')
    for si_, s in enumerate(surfs):
        for red in (0, 1):
            for sup in (0, 1):
                for ti_ in (0, 1):
                    r = f"(resolve {s} {bs(red == 1)} {bs(sup == 1)})"
                    lines.append(
                        f'#eval IO.println ("LRES {si_} {red} {sup} {ti_} "'
                        f' ++ toString (si {r}.1) ++ " " ++ toString (ri {r}.2)'
                        f' ++ " " ++ toString (b2i (chrome {bs(ti_ == 1)} {r}.2)))')
    for si_, s in enumerate(surfs):
        for red in (0, 1):
            p = f"(resolve {s} false true)"
            nx = f"(refresh {p} {bs(red == 1)})"
            nx2 = f"(refresh {nx} true)"
            lines.append(
                f'#eval IO.println ("LREFR {si_} {red} " ++ toString (si {nx}.1)'
                f' ++ " " ++ toString (ri {nx}.2)'
                f' ++ " " ++ toString (b2i (chrome true {nx}.2))'
                f' ++ " " ++ toString (si {nx2}.1) ++ " " ++ toString (ri {nx2}.2))')
    for si_, s in enumerate(surfs):
        lines.append(
            f'#eval IO.println ("LSETUP {si_}" ++ (setup {s}).foldl (fun acc t => acc ++ " " ++ toString (ti t)) "")')
        for held in ({2, 3, 5, 7}):
            for ok in (0, 1):
                lines.append(
                    f'#eval IO.println ("LSNAP {si_} {held} {ok} "'
                    f' ++ toString (snapPub {s} {held} {bs(ok == 1)}))')
    driver = lean_dir / "Driver.lean"
    driver.write_text("\n".join(lines) + "\n")
    # Resolve the pinned executable before switching to the Raven evidence tree.
    lean = subprocess.check_output(["mise", "which", "lean"], cwd=ROOT,
                                   text=True, timeout=30).strip()
    if not Path(lean).is_absolute() or not Path(lean).is_file():
        raise ValueError("mise did not resolve the project Lean executable")
    rc, _ = run("lean-module", [lean, "-o", "Backdrop.olean", "Backdrop.lean"],
                cwd=lean_dir)
    check(rc == 0, "lean module compiles")
    rc, out = run("lean-vectors", [lean, "Driver.lean"], cwd=lean_dir,
                  env_extra={"LEAN_PATH": str(lean_dir)})
    check(rc == 0, "lean driver runs")
    parsed = [l.split() for l in out.splitlines() if l.split()]
    return parsed


def vectors_and_capture():
    lean_rows = lean_vectors()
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
        {{8, 4, 4, 2, 4}}, {{8, 2, 4, 2, 4}}, {{8, 6, 4, 4, 4}},
        {{8, 4, 4, 6, 4}}, {{8, 2, 4, 7, 4}}, {{8, 6, 4, 5, 4}},
    }}
    for c in cases {{
        d, ch, a, k, b := c[0], c[1], c[2], c[3], c[4]
        alpha_n, chan_n, ok := bd.blend_bounded(d, ch, a, k, b)
        ab := bd.byte_round(alpha_n, d * d)
        cb := bd.byte_round(chan_n, d * d * d)
        fmt.printfln("VEC %d %d %d %d %d %d %d %v", d, ch, a, k, b, ab, cb, ok)
    }}
    surfs := [3]bd.Surface{{.Opaque, .Transparent, .Blurred}}
    for si in 0 ..< 3 {{
        for red in 0 ..< 2 {{
            for sup in 0 ..< 2 {{
                for ti in 0 ..< 2 {{
                    cand := bd.resolve({{surfs[si], ti == 1}}, red == 1, sup == 1)
                    fmt.printfln("RES %d %d %d %d %d %d %d", si, red, sup, ti, int(cand.surface), int(cand.fallback), 1 if cand.transparent_titlebar else 0)
                }}
            }}
        }}
    }}
    for si in 0 ..< 3 {{
        base := bd.resolve({{surfs[si], true}}, false, true)
        for red in 0 ..< 2 {{
            nx := bd.refresh(base, red == 1)
            nx2 := bd.refresh(nx, true)
            fmt.printfln("REFR %d %d %d %d %d %d %d", si, red, int(nx.surface), int(nx.fallback), 1 if nx.transparent_titlebar else 0, int(nx2.surface), int(nx2.fallback))
        }}
        fmt.printf("SETUP %d %d", si, bd.setup_count(surfs[si]))
        for i in 0 ..< bd.setup_count(surfs[si]) {{
            tok, _ := bd.setup_token(surfs[si], i)
            fmt.printf(" %d", int(tok))
        }}
        fmt.println()
        for held in ([4]int{{2, 3, 5, 7}}) {{
            for okb in 0 ..< 2 {{
                _, pub := bd.snapshot(base, held, okb == 1)
                fmt.printfln("SNAP %d %d %d %d", si, held, okb, 1 if pub else 0)
            }}
        }}
    }}
    w: ui.Window
    ui.window_init(&w)
    defer ui.window_close(&w)
    if ui.begin_frame(&w, {{0, 0, 200, 120}}) != .None {{os.exit(1)}}
    if ui.add_decoration(&w, {{20, 20, 80, 50}}, .Ordinary, {{0.25, 0.5, 0.75, 1}}) != .None {{os.exit(1)}}
    if ui.add_decoration(&w, {{120, 20, 60, 40}}, .Ordinary, {{0.5, 0.25, 0.75, 0.5}}) != .None {{os.exit(1)}}
    if ui.add_decoration(&w, {{40, 30, 40, 30}}, .Ordinary, {{0.75, 0.25, 0.5, 0.5}}) != .None {{os.exit(1)}}
    if ui.add_decoration(&w, {{130, 70, 40, 30}}, .Ordinary, {{0.75, 0.875, 0.25, 1}}) != .None {{os.exit(1)}}
    if _, err := ui.commit_frame(&w); err != .None {{os.exit(1)}}
    p: paint.Painter
    if paint.init(&p, {{max_quads = 64, max_labels = 2}}) != .None {{os.exit(1)}}
    defer paint.destroy(&p)
    labels := [1]paint.Label{{{{text = "Hi", size_pt = 20, tint = {{1, 1, 1, 1}}, baseline = {{28, 44}}, clip = {{20, 20, 80, 50}}}}}}
    clears := [2][4]f32{{{{0.25, 0.25, 0.5, 0.5}}, {{0.75, 0.875, 0.625, 0.5}}}}
    gen := u64(0)
    for ci in 0 ..< 2 {{
        for scale in ([2]f64{{1, 2}}) {{
            gen += 1
            img, e := paint.capture(&p, {{scene = &w, generation = gen, width = 200, height = 120, scale = scale, clear = clears[ci], labels = labels[:]}})
            if e != .None {{os.exit(1)}}
            idx :: proc(img: paint.Pixels, x, y: int) -> int {{ return y * img.stride + 4 * x }}
            for pt in ([5][2]int{{{{5, 5}}, {{150, 35}}, {{90, 25}}, {{50, 45}}, {{145, 80}}}}) {{
                x := int(f64(pt[0]) * scale)
                y := int(f64(pt[1]) * scale)
                i := idx(img, x, y)
                fmt.printfln("SAMPLE %v %d %d %d %d %d %d %d", scale, ci, x, y, img.data[i], img.data[i + 1], img.data[i + 2], img.data[i + 3])
            }}
            bright := 0
            for yy in int(20 * scale) ..< int(70 * scale) {{
                for xx in int(20 * scale) ..< int(100 * scale) {{
                    i := idx(img, xx, yy)
                    if img.data[i] > 200 && img.data[i + 1] > 200 && img.data[i + 2] > 200 {{bright += 1}}
                }}
            }}
            fmt.printfln("LABEL %v %d %d", scale, ci, bright)
            paint.release(&img)
        }}
    }}
}}
'''
    (prog_dir / "main.odin").write_text(src)
    rc, out = run("vectors", ["odin", "run", str(prog_dir), "-vet", "-o:none",
                              f"-out:{EVIDENCE / 'vectors-bin'}"])
    check(rc == 0, "vectors program runs")
    if rc != 0:
        return
    # Independent exact oracle for the rational vectors, cross-checked
    # three ways: Lean driver, Odin package, and this oracle.
    def byte_round(num, den):
        return (255 * num + den // 2) // den

    def resolve_py(s, red, sup, title):
        if s == 0:
            return (0, 0, title)
        if red:
            return (0, 1, 0)
        if s == 2 and not sup:
            return (0, 2, 0)
        return (s, 0, title)

    def refresh_py(prev, red):
        if red and prev[0] != 0:
            return (0, 1, 0)
        return prev

    setups = {0: [1, 2, 7], 1: [1, 2, 3, 6, 7], 2: [1, 2, 3, 4, 5, 6, 7]}
    lean = {}
    for parts in lean_rows:
        if parts and parts[0].startswith("L"):
            lean.setdefault(parts[0], []).append(parts[1:])
    odin = {}
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0] in ("VEC", "RES", "REFR", "SETUP", "SNAP", "SAMPLE", "LABEL"):
            odin.setdefault(parts[0], []).append(parts[1:])
    # Rational arithmetic: Lean LVEC == Odin VEC == oracle.
    check(len(lean.get("LVEC", [])) == 16, "all lean vectors printed")
    check(len(odin.get("VEC", [])) == 16, "all odin vectors printed")
    lean_vec = {}
    for p in lean.get("LVEC", []):
        d, c, a, k, b = (int(x) for x in p[0:5])
        lean_vec[(d, c, a, k, b)] = (int(p[5]), int(p[6]), int(p[7]), int(p[8]), int(p[9]))
    for p in odin.get("VEC", []):
        d, c, a, k, b, ab, cb = (int(x) for x in p[0:7])
        alpha_n = a * d + (d - a) * b
        chan_n = c * a * d + (d - a) * k * b
        check(ab == byte_round(alpha_n, d * d), f"vector alpha d={d} c={c} a={a} k={k} b={b}")
        check(cb == byte_round(chan_n, d * d * d), f"vector channel d={d} c={c} a={a} k={k} b={b}")
        lv = lean_vec.get((d, c, a, k, b))
        check(lv == (c * a, alpha_n, chan_n, ab, cb),
              f"lean agrees with odin d={d} c={c} a={a} k={k} b={b} lean={lv}")
    # Resolution / refresh / plans / snapshot gate: Lean == Odin == oracle.
    def rowset(rows, n):
        return {tuple(int(x) for x in p[:n]) for p in rows}

    exp_res = {(s, r, u, t) + resolve_py(s, r == 1, u == 1, t)
               for s in range(3) for r in range(2) for u in range(2) for t in range(2)}
    check(rowset(odin.get("RES", []), 7) == exp_res, "odin resolve table matches oracle")
    check(rowset(lean.get("LRES", []), 7) == exp_res, "lean resolve table matches oracle")
    exp_refr = set()
    for s in range(3):
        for r in range(2):
            base = resolve_py(s, False, True, 1)
            nx = refresh_py(base, r == 1)
            nx2 = refresh_py(nx, True)
            exp_refr.add((s, r) + nx + nx2[:2])
    check(rowset(odin.get("REFR", []), 7) == exp_refr, "odin refresh matches oracle")
    check(rowset(lean.get("LREFR", []), 7) == exp_refr, "lean refresh matches oracle")
    for rows, tag in ((odin.get("SETUP", []), "odin"), (lean.get("LSETUP", []), "lean")):
        got = {}
        for p in rows:
            nums = [int(x) for x in re.findall(r"-?\d+", " ".join(p))]
            got[nums[0]] = nums[2:] if tag == "odin" else nums[1:]
        check(got == setups, f"{tag} setup plans match oracle")
    exp_snap = {(s, h, ok, 1 if (ok == 1 and h == len(setups[s])) else 0)
                for s in range(3) for h in (2, 3, 5, 7) for ok in range(2)}
    check(rowset(odin.get("SNAP", []), 4) == exp_snap, "odin snapshot gate matches oracle")
    check(rowset(lean.get("LSNAP", []), 4) == exp_snap, "lean snapshot gate matches oracle")
    # 1x/2x capture over dark and light fractional clears: clear-only,
    # translucent over clear, opaque panel, translucent over panel and
    # opaque patch. Endpoint alpha is exact; interior blends within
    # one code of the float oracle (UNorm rounding only).
    def premul_byte(chan, alpha):
        return int(255 * chan * alpha + 0.5)

    clears = [(0.25, 0.25, 0.5, 0.5), (0.75, 0.875, 0.625, 0.5)]
    panel = (0.25, 0.5, 0.75, 1.0)
    quad_clear = (0.5, 0.25, 0.75, 0.5)
    quad_panel = (0.75, 0.25, 0.5, 0.5)
    patch = (0.75, 0.875, 0.25, 1.0)

    def over(src, dst):
        # dst is premultiplied (r,g,b,a); src straight.
        rgb = tuple(s * src[3] + dnc * (1 - src[3]) for s, dnc in zip(src[:3], dst[:3]))
        return rgb + (src[3] + dst[3] * (1 - src[3]),)

    def to_bgra(pre):
        return (premul_byte(pre[2], 1), premul_byte(pre[1], 1),
                premul_byte(pre[0], 1), premul_byte(pre[3], 1))

    def expected_for(ci):
        cl = clears[ci]
        base = (cl[0] * cl[3], cl[1] * cl[3], cl[2] * cl[3], cl[3])
        pan = over(panel, base)
        return {
            (5, 5): to_bgra(base),
            (150, 35): to_bgra(over(quad_clear, base)),
            (90, 25): to_bgra(pan),
            (50, 45): to_bgra(over(quad_panel, pan)),
            (145, 80): to_bgra(over(patch, base)),
        }

    endpoint_pts = {(90, 25), (50, 45), (145, 80)}
    samples = odin.get("SAMPLE", [])
    check(len(samples) == 20, f"exact sample count (got {len(samples)})")
    seen_samples = {}
    for p in samples:
        scale = float(p[0])
        ci = int(p[1])
        x, y = int(p[2]), int(p[3])
        got = tuple(int(v) for v in p[4:8])  # BGRA
        pt = (int(x / scale), int(y / scale))
        seen_samples[(scale, ci, pt)] = got
        exp_bgra = expected_for(ci)[pt]
        ok = all(abs(g - e) <= 1 for g, e in zip(got, exp_bgra))
        check(ok, f"capture sample scale={scale} clear={ci} pt={pt} got={got} want~{exp_bgra}")
        if pt in endpoint_pts:
            check(got[3] == 255, f"exact endpoint alpha scale={scale} clear={ci} pt={pt} got={got}")
        else:
            check(got[3] < 255, f"fractional alpha scale={scale} clear={ci} pt={pt} got={got}")
    check(len(seen_samples) == 20, "every expected sample seen exactly once")
    # Dark/light owned backgrounds: the same translucent quad over a
    # light clear reads brighter than over a dark clear, and the
    # dyadic Lean/Odin rational vectors agree with the GPU readback.
    for scale in (1.0, 2.0):
        dark = seen_samples.get((scale, 0, (150, 35)))
        light = seen_samples.get((scale, 1, (150, 35)))
        check(dark is not None and light is not None, f"quad-over-clear at scale={scale}")
        if dark and light:
            check(all(l > dk for l, dk in zip(light[:3], dark[:3])),
                  f"light clear brighter than dark at scale={scale} light={light} dark={dark}")
            check(abs(light[3] - dark[3]) <= 1, f"same blended alpha over both clears scale={scale}")
        for ci, ks in ((0, (2, 2, 4)), (1, (6, 7, 5))):
            got = seen_samples.get((scale, ci, (150, 35)))
            for ch_i, c in enumerate((4, 2, 6)):
                lv = lean_vec.get((8, c, 4, ks[ch_i], 4))
                if got is not None and lv is not None:
                    exp_b = lv[4]
                    got_b = got[2 - ch_i]
                    check(abs(got_b - exp_b) <= 1,
                          f"lean/gpu channel scale={scale} clear={ci} ch={ch_i} got={got_b} lean={exp_b}")
    # Labels actually rendered: bright glyph-core pixels in the clip.
    labels_seen = odin.get("LABEL", [])
    check(len(labels_seen) == 4, "label counts printed for every capture")
    for p in labels_seen:
        scale = float(p[0])
        count = int(p[2])
        check(count >= 8 * scale * scale,
              f"label glyph pixels scale={scale} clear={p[1]} count={count}")


def corrupted_replay():
    replay_bin = EVIDENCE / "replay-bin"
    rc, _ = run("replay-build", ["odin", "build", PKG + "/replay", "-vet", "-o:none",
                                 f"-out:{replay_bin}"])
    check(rc == 0, "replay builds")
    if rc != 0:
        return
    rc, out = run("replay-directed", [str(replay_bin), "--directed"])
    directed_names = ("effectFailureTest", "attachmentFailureTest", "deniedTest",
                      "trackingFailureTest", "nativeTest")
    check(rc == 0 and all(n in out for n in directed_names),
          "all five directed runs pass")
    rc, out = run("replay-negative", [str(replay_bin), "--negative"])
    check(rc == 0 and "negative test" in out, "negative replay self-test passes")
    rc, out = run("quint-simulate-1", ["bin/raven", "quint", "simulate",
                                      PKG + "/appearance.qnt", "safe", "1", "60", "12345"])
    m = re.search(r"ITF directory (.+) \(seed \d+\)", out)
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
    # Edit only the staged copy; the original keeps its bytes, inode and
    # ctime, so verify.py's unchanged-input snapshot still holds.
    target = STAGE / path
    original = (ROOT / path).read_bytes()
    if target.read_bytes() != original:
        check(False, f"{name}: staged copy matches the original before mutation")
        return
    text = original.decode()
    if text.count(old) != 1:
        check(False, f"{name}: mutation anchor present exactly once")
        return
    try:
        target.write_text(text.replace(old, new, 1))
        check(target.read_bytes() != original, f"{name}: mutation changed the staged file")
        rc, out = run(name + "-mutated", baseline, cwd=STAGE)
        check(rc == 1, f"{name}: mutated tree fails")
        check(re.search(r"^\[ERROR\] [^\n]*? \[\w+_test\.odin:\d+:" + re.escape(needle) + r"\(\)\] ", out, re.M),
              f"{name}: failure at target assertion ({needle})")
    finally:
        target.write_bytes(original)
    check(target.read_bytes() == original, f"{name}: staged file restored byte-for-byte")
    rc, out = run(name + "-restored", baseline, cwd=STAGE)
    check(rc == 0 and "All tests were successful." in out, f"{name}: restored tree passes")


def window_mut_cmd(name):
    return ["odin", "test", "window", "-vet", "-o:none",
            "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_INLINE=true",
            f"-out:{EVIDENCE / (name + '-bin')}"]


def package_isolation():
    """Portable-package isolation, separate from the consumer closure."""
    rc, out = run("deps-portable", ["python", "-B",
                                   ".agents/skills/odin-package-design/scripts/deps.py",
                                   PKG])
    dirs = [l.strip() for l in out.splitlines() if l.strip()]
    check(rc == 0 and dirs == [PKG],
          f"portable deps closure is exactly {PKG} (got rc={rc} dirs={dirs})")
    native = ("vendor:darwin/", "core:sys/darwin/")
    problems = []
    for f in sorted((ROOT / PKG).glob("*.odin")):
        for name in re.findall(r'^\s*(?:foreign\s+)?import\s+(?:\w+\s+)?"([^"]+)"',
                               f.read_text(), re.M):
            if name.startswith(native) or name.endswith(".framework"):
                problems.append(f"{f.name}: {name}")
    check(not problems, f"no native imports in {PKG}/*.odin (got {problems})")
    rc, _ = run("darwin-imports", ["python", "-B",
                                   ".agents/skills/odin-package-design/scripts/darwin_imports.py",
                                   "."])
    check(rc == 0, "darwin_imports.py . passes")


def main():
    try:
        rc, out = backdrop_test("baseline-backdrop")
        check(rc == 0 and "All tests were successful" in out, "baseline backdrop tests pass")
        rc, out = window_test("baseline-window")
        check(rc == 0 and "All tests were successful" in out, "baseline window tests pass")
        vectors_and_capture()
        corrupted_replay()
        package_isolation()
        stage_copy()
        rc, out = backdrop_test("staged-baseline-backdrop", cwd=STAGE)
        check(rc == 0 and "All tests were successful" in out, "staged baseline backdrop tests pass")
        rc, out = window_test("staged-baseline-window", cwd=STAGE)
        check(rc == 0 and "All tests were successful" in out, "staged baseline window tests pass")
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
                  "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_INLINE=true",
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
        mutation("darwin-alpha-mutation", "window/backdrop_darwin.odin",
                 'intrinsics.objc_send(nil, layer, "setOpaque:", bool(false))',
                 'intrinsics.objc_send(nil, layer, "setOpaque:", bool(true))',
                 window_mut_cmd("darwin-alpha-mut-bin"),
                 "backdrop_darwin_layer_flags_and_solid_backing")
        mutation("darwin-ownership-mutation", "window/backdrop_darwin.odin",
                 'intrinsics.objc_send(nil, ns.view, "removeFromSuperview")',
                 'intrinsics.objc_send(nil, ns.view, "setHidden:", bool(true))',
                 window_mut_cmd("darwin-own-mut-bin"),
                 "backdrop_darwin_blurred_hierarchy_downgrade_and_token_unwind")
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
