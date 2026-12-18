"""Executable controls for retained window retirement.

Receives a private evidence directory. Every source tree used here is copied
into that directory first; the checkout is never written. Runs clean,
mutated and restored builds with full logs, checks the 1200 Lean/Odin
decision vectors, replays directed Quint witnesses, and requires a corrupted
trace to fail on the corrupted column. Prints RETIREMENT_CONTROLS_OK alone
only on full success.
"""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PKG = 'window/retirement'
VALS = [0, 1, 2, 4294967294, 4294967295]


class Fail(Exception):
    pass


def tool(name):
    # Resolve with the checkout's mise config, even when a control runs
    # in an isolated copy outside the checkout or PATH has an elan shim.
    executable = subprocess.check_output(
        ["mise", "which", name], cwd=ROOT, text=True, timeout=30
    ).strip()
    if not Path(executable).is_absolute() or not os.access(executable, os.X_OK):
        raise Fail(f"missing pinned tool: {name}")
    return [executable]


class Controls:
    def __init__(self, evidence):
        self.ev = Path(evidence).resolve()
        self.logs = self.ev / 'logs'
        self.tmp = self.ev / 'tmp'
        self.bin = self.ev / 'bin'
        for d in (self.logs, self.tmp, self.bin):
            d.mkdir(parents=True, exist_ok=True)
        self.env = {**os.environ, 'TMPDIR': str(self.tmp), 'TMP': str(self.tmp),
                    'TEMP': str(self.tmp), 'MTL_DEBUG_LAYER': '1', 'MISE_JOBS': '1'}
        self.n = 0

    def run(self, cmd, cwd, label, expect=0, timeout=900):
        self.n += 1
        log = self.logs / f'{self.n:02d}-{label}.log'
        try:
            r = subprocess.run(cmd, cwd=cwd, env=self.env, text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               timeout=timeout)
            out, rc = r.stdout or '', r.returncode
        except subprocess.TimeoutExpired as exc:
            out, rc = (exc.stdout.decode() if isinstance(exc.stdout, bytes) else (exc.stdout or '')), 'timeout'
        log.write_text('$ ' + ' '.join(cmd) + f'\n(cwd {cwd})\n' + out + f'\nexit {rc}\n')
        print(f'[{self.n}] {label}: exit {rc} (log {log})', flush=True)
        if expect is not None and rc != expect:
            raise Fail(f'{label}: exit {rc}, expected {expect}; see {log}')
        return rc, out, log

    def copy_sources(self, dest):
        dest.mkdir(parents=True, exist_ok=True)
        ignore = shutil.ignore_patterns('__pycache__', '*.olean')
        # The native backdrop test exercises IME. Its text tests also import paths.
        for name in ('window', 'metal', 'gpu', 'ime', 'text', 'paths'):
            shutil.copytree(ROOT / name, dest / name, ignore=ignore)
        qdir = dest / 'vendor' / 'raven' / 'quint-odin'
        qdir.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(ROOT / 'vendor' / 'raven' / 'quint-odin', qdir, ignore=ignore)
        return dest

    def window_test(self, src, label, expect=0, target=None):
        out_bin = self.bin / (label + '-window')
        return self.run(tool('odin') + ['test', 'window', '-vet', '-o:none',
                                        '-define:ODIN_TEST_INLINE=true', '-define:ODIN_TEST_THREADS=1',
                                        *(['-define:ODIN_TEST_NAMES=' + target] if target else []),
                                        '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                                        '-out:' + str(out_bin)],
                        src, label + '-window', expect=expect)

    def check(self):
        src = self.copy_sources(self.ev / 'src')
        # Timeout and allocation controls live in the retained window tests;
        # inventory them in the copied sources before running anything.
        test_src = (src / 'window' / 'retained_test.odin').read_text()
        for name in ('retained_budget_zero_pending_until_late_completion',
                     'retained_never_completing_across_turns_then_discharge',
                     'retained_allocation_failure_is_done',
                     'retained_injected_clock_exact_expiry_and_slot_exhaustion'):
            if name not in test_src:
                raise Fail(f'missing preserved control test {name}')
        print('preserved timeout/allocation controls inventoried', flush=True)
        self.vectors(src)
        self.deps_checks(src)
        self.clean_builds(src)
        trace = self.directed_trace(src)
        self.corrupted_replay(trace)
        self.mutations(src)
        self.restored(src)

    def vectors(self, src):
        tuples = [(p, d, n, t, op, late, ready)
                  for p in (0, 1, 2) for d in VALS for n in VALS
                  for t in (0, 1) for op in (0, 1) for late in (0, 1) for ready in (0, 1)]
        if len(tuples) != 1200 or len(set(tuples)) != 1200:
            raise Fail('vector tuple generation is not 1200 distinct inputs')
        # Lean side: private copy of the audited proof source plus #eval lines.
        lean_dir = self.ev / 'lean'
        lean_dir.mkdir(exist_ok=True)
        proof = (src / PKG / 'proofs' / 'Retirement.lean').read_text()
        driver = lean_dir / 'vectors.lean'
        lines = [proof.rstrip()]
        for (p, d, n, t, op, late, ready) in tuples:
            lines.append(f'#eval Retirement.vector {p} {d} {t} {op} {n} {late} {ready}')
        driver.write_text('\n'.join(lines) + '\n')
        _, out, _ = self.run(tool('lean') + [str(driver)], ROOT, 'lean-vectors')
        lean_rows = []
        for line in out.splitlines():
            nums = re.findall(r'-?\d+', line)
            if len(nums) == 4 and line.strip().startswith('['):
                lean_rows.append(tuple(int(x) for x in nums))
        if len(lean_rows) != 1200:
            raise Fail(f'lean vectors: parsed {len(lean_rows)} rows, expected 1200')
        # Odin side: production step through a private vector_check program.
        vc = src / PKG / 'vector_check'
        vc.mkdir(parents=True, exist_ok=True)
        (vc / 'main.odin').write_text('''package main
import "core:fmt"
import retdec ".."
main :: proc() {
\tvals := [5]u32{0, 1, 2, 4294967294, 4294967295}
\tfor p in ([3]u32{0, 1, 2}) {
\t\tfor d in vals {
\t\t\tfor n in vals {
\t\t\t\tfor t in ([2]u32{0, 1}) {
\t\t\t\t\tfor op in ([2]u32{0, 1}) {
\t\t\t\t\t\tfor late in ([2]u32{0, 1}) {
\t\t\t\t\t\t\tfor ready in ([2]u32{0, 1}) {
\t\t\t\t\t\t\t\tph, debt, timed, fx := retdec.vector(p, d, t, op, n, late, ready)
\t\t\t\t\t\t\t\tfmt.printfln("%d %d %d %d %d %d %d %d %d %d %d", p, d, t, op, n, late, ready, ph, debt, 1 if timed else 0, retdec.vector_effect(fx))
\t\t\t\t\t\t\t}
\t\t\t\t\t\t}
\t\t\t\t\t}
\t\t\t\t}
\t\t\t}
\t\t}
\t}
}
''')
        odin_bin = self.bin / 'vector-check'
        self.run(tool('odin') + ['build', PKG + '/vector_check', '-vet', '-o:none',
                                 '-out:' + str(odin_bin)], src, 'vector-build')
        _, out, _ = self.run([str(odin_bin)], self.ev, 'odin-vectors')
        odin_rows = []
        for line in out.splitlines():
            parts = line.split()
            if len(parts) == 11:
                odin_rows.append(tuple(int(x) for x in parts[7:11]))
        if len(odin_rows) != 1200:
            raise Fail(f'odin vectors: parsed {len(odin_rows)} rows, expected 1200')
        if lean_rows != odin_rows:
            for i, (a, b) in enumerate(zip(lean_rows, odin_rows)):
                if a != b:
                    raise Fail(f'vector {i} {tuples[i]}: lean {a} != odin {b}')
            raise Fail('vector row count mismatch')
        print('vectors: 1200 lean/odin rows identical', flush=True)

    def deps_checks(self, src):
        # Compiler dependency closure on the copied sources: the portable
        # package and the replay must not pull in window/metal/gpu (hence no
        # Darwin imports), and the consumer must reach the real window and
        # retirement packages without test sources.
        deps = ROOT / '.agents' / 'skills' / 'odin-package-design' / 'scripts' / 'deps.py'
        odin_dir = str(Path(tool('odin')[0]).resolve().parent)
        path = self.env.get('PATH', '')
        if odin_dir not in path.split(os.pathsep):
            self.env['PATH'] = odin_dir + (os.pathsep + path if path else '')
        script = [sys.executable, '-B', str(deps)]
        # `window` cannot be a --forbid dir for the two packages nested
        # under it (their own directory is relative to it), so their exact
        # printed closure directory sets are asserted instead; metal/gpu
        # are forbidden outright.
        cases = [
            ('deps-retirement', [PKG, '--require', PKG,
                                 '--forbid', 'metal', '--forbid', 'gpu'],
             {PKG}),
            ('deps-replay', [PKG + '/replay', '--require', PKG,
                             '--require', 'vendor/raven/quint-odin',
                             '--forbid', 'metal', '--forbid', 'gpu'],
             {PKG, PKG + '/replay', 'vendor/raven/quint-odin'}),
            ('deps-consumer', [PKG + '/consumer', '--require', PKG, '--require', 'window',
                               '--forbid-tests-under', 'window'], None),
        ]
        for label, args, want_dirs in cases:
            _, out, log = self.run(script + args, src, label)
            if want_dirs is not None:
                got = {line.strip() for line in out.splitlines() if line.strip()}
                if got != want_dirs:
                    raise Fail(f'{label}: closure dirs {sorted(got)}, expected {sorted(want_dirs)}; see {log}')
            print(f'{label}: closure ok (see {log})', flush=True)

    def clean_builds(self, src):
        _, out, _ = self.window_test(src, 'clean')
        if 'All tests were successful' not in out:
            raise Fail('clean window tests did not report success')
        ret_bin = self.bin / 'clean-retirement'
        _, out, _ = self.run(tool('odin') + ['test', PKG, '-vet', '-o:none',
                                             '-define:ODIN_TEST_RANDOM_SEED=12345',
                                             '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                                             '-out:' + str(ret_bin)], src, 'clean-retirement')
        if 'All tests were successful' not in out:
            raise Fail('clean retirement tests did not report success')
        replay_bin = self.bin / 'retirement-replay'
        self.run(tool('odin') + ['build', PKG + '/replay', '-vet', '-o:none',
                                 '-out:' + str(replay_bin)], src, 'replay-build')
        self.replay_bin = replay_bin
        _, out, _ = self.run([str(replay_bin), '--directed'], self.ev, 'replay-directed')
        if 'directed: lateTest and hostTest ok' not in out:
            raise Fail('directed witnesses failed')
        _, out, _ = self.run([str(replay_bin), '--negative'], self.ev, 'replay-negative')
        if 'every mutated column was rejected' not in out:
            raise Fail('replay negative test failed')
        consumer_bin = self.bin / 'retirement-consumer'
        self.run(tool('odin') + ['build', PKG + '/consumer', '-vet', '-o:none',
                                 '-out:' + str(consumer_bin)], src, 'consumer-build')
        _, out, _ = self.run([str(consumer_bin)], self.ev, 'consumer-run')
        if not re.search(r'^RETIREMENT_CONSUMER_OK$', out, re.M):
            raise Fail('consumer did not print RETIREMENT_CONSUMER_OK')

    def directed_trace(self, src):
        # Quint 0.35.0 executes named `run ...Test` definitions via
        # `quint test --match <name>` and exports each trace through the
        # `{test}` out-itf template. A bare relative template with cwd set
        # to the trace directory avoids the Rust backend splitting absolute
        # templates at dots. Exit 0 is required: no silent fallback.
        traces = self.ev / 'traces'
        traces.mkdir(exist_ok=True)
        spec = str(ROOT / PKG / 'lifetime.qnt')
        chosen = None
        for name in ('lateTest', 'hostTest'):
            self.run(tool('quint') + ['test', spec, '--backend', 'rust',
                                      '--match', '^' + name + '$',
                                      '--max-samples', '1', '--seed', '12345',
                                      '--out-itf', '{test}.itf.json'],
                     traces, 'quint-' + name)
            out_file = traces / (name + '.itf.json')
            if not out_file.exists():
                raise Fail(f'directed trace {name} was not produced')
            _, rout, _ = self.run([str(self.replay_bin), str(out_file)],
                                  self.ev, 'replay-' + name)
            if 'Replayed 1 traces' not in rout:
                raise Fail(f'directed trace {name} was not replayed')
            if name == 'lateTest':
                chosen = out_file
        return chosen

    def corrupted_replay(self, trace):
        data = json.loads(Path(trace).read_text())
        states = data.get('states') or []
        target = None
        seen_close = False
        for i, row in enumerate(states):
            if not isinstance(row, dict):
                continue
            op = row.get('op')
            if isinstance(op, dict):
                op = next((v for v in op.values() if isinstance(v, str)), None)
            if op == 'close':
                seen_close = True
            # Corrupt a non-init, post-close sample row of the directed
            # lateTest trace (its first expiry sample), never row 0.
            if i == 0 or not seen_close or op != 'sample':
                continue
            if 'timed' in row:
                v = row['timed']
                if isinstance(v, dict) and '#bigint' in v:
                    row['timed'] = {'#bigint': str(int(v['#bigint']) + 1)}
                    target = i
                    break
                if isinstance(v, int):
                    row['timed'] = v + 1
                    target = i
                    break
        if target is None:
            raise Fail('no timed column found to corrupt')
        bad = self.ev / 'traces' / 'corrupt.itf.json'
        bad.write_text(json.dumps(data))
        rc, out, log = self.run([str(self.replay_bin), str(bad)], self.ev,
                                'replay-corrupt', expect=None)
        if rc == 0:
            raise Fail(f'corrupted trace replayed cleanly; see {log}')
        if 'timed' not in out or f'step {target}' not in out:
            raise Fail(f'corruption did not fail on the intended row {target}; see {log}')
        print(f'corrupted trace rejected at row {target} (field timed)', flush=True)

    def mutate(self, name, relpath, anchor, replacement, src):
        work = self.ev / name / 'src'
        shutil.copytree(src, work, ignore=shutil.ignore_patterns(
            'vector_check', '__pycache__'))
        path = work / relpath
        text = path.read_text()
        if anchor not in text:
            raise Fail(f'mutation {name}: anchor not found in {relpath}')
        path.write_text(text.replace(anchor, replacement, 1))
        return work

    def reject_mutant(self, work, label, target, reason):
        # A missing completion is intentionally permanent. Running unrelated
        # blocking-window tests on this mutant would wait for it forever.
        rc, out, log = self.window_test(work, label, expect=None, target=target)
        expected = r'^ - window\.' + re.escape(target) + r'\s+' + re.escape(reason) + r'\s*$'
        if (rc != 1 or not re.search(expected, out, re.M) or
                not re.search(r'^Finished 1 test in .* The test failed\.$', out, re.M)):
            raise Fail(f'{label} did not fail its designated assertion; see {log}')
        print(f'{label} caught by {target}', flush=True)

    def mutations(self, src):
        # 1. Premature renderer release: treat positive GPU debt as zero in
        # the initial drain, releasing while a completion is outstanding.
        anchor1 = 'if obs.remaining == 0 {\n\t\t\tready := ret_reconcile(o, obs.snap)'
        work1 = self.mutate('mut-premature', 'window/retained.odin', anchor1,
                            'if true {\n\t\t\tready := ret_reconcile(o, obs.snap)', src)
        self.reject_mutant(work1, 'mut-premature', 'retained_budget_zero_pending_until_late_completion',
                           'expected rep.status to be Pending, got Done')
        # 2. Missing late completion: gpu_record stops publishing `finished`.
        anchor2 = 'intrinsics.atomic_add_explicit(&s.finished, 1, .Release)'
        work2 = self.mutate('mut-late', 'window/frame.odin', anchor2,
                            '/* control mutation: finished deliberately not incremented */', src)
        self.reject_mutant(work2, 'mut-late', 'retained_never_completing_across_turns_then_discharge',
                           'expected done.status to be Done, got Pending')
        # 3. Host-debt bypass: feed consent to the zero-debt sample in the
        # initial drain regardless of the host reconcile answer, so a host
        # deferral discharges (and releases) immediately at zero GPU debt.
        anchor3 = 'ready := ret_reconcile(o, obs.snap)\n\t\t\treturn ret_feed(o, retdec.sample(0, expired, ready))'
        work3 = self.mutate('mut-host', 'window/retained.odin', anchor3,
                            '_ = ret_reconcile(o, obs.snap)\n\t\t\treturn ret_feed(o, retdec.sample(0, expired, true))', src)
        self.reject_mutant(work3, 'mut-host', 'retained_host_deferral_at_zero_debt',
                           'expected rep.status to be Pending, got Done')

    def restored(self, src):
        work = self.ev / 'restored' / 'src'
        shutil.copytree(src, work, ignore=shutil.ignore_patterns('vector_check', '__pycache__'))
        _, out, log = self.window_test(work, 'restored')
        if 'All tests were successful' not in out:
            raise Fail(f'restored build did not pass; see {log}')
        print('restored build passes with identical assertions', flush=True)


def main():
    if len(sys.argv) != 2:
        print('usage: controls.py EVIDENCE_DIR', file=sys.stderr)
        return 2
    controls = Controls(sys.argv[1])
    try:
        controls.check()
    except Fail as exc:
        print(f'RETIREMENT_CONTROLS_FAIL: {exc}', file=sys.stderr)
        return 1
    print('RETIREMENT_CONTROLS_OK')
    return 0


if __name__ == '__main__':
    sys.exit(main())
