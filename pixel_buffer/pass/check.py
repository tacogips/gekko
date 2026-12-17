#!/usr/bin/env python3
"""Fail-closed entry point for scoped-pass verification."""
import hashlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
import stat
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
STAGES = frozenset(('lean', 'vectors', 'quint', 'replay', 'debug', 'speed',
                    'deps', 'native', 'mutations', 'benchmark'))


def fingerprint_tree(root):
    """Fingerprint every regular file in a source tree, rejecting links.

    Callers must choose all relevant source trees and compare the complete
    mapping before publishing evidence. Paths are relative to the supplied
    root so additions and removals are visible as well as content changes.
    """
    result = {}
    def visit(directory):
        for path in sorted(directory.iterdir()):
            info = path.lstat()
            if stat.S_ISDIR(info.st_mode):
                visit(path)
            elif stat.S_ISREG(info.st_mode):
                result[path.relative_to(root).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
            else:
                raise ValueError(f'non-regular source entry: {path}')
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError('source root must be a directory')
    visit(root)
    return result


def validate_stage_logs(evidence, stages, started_ns, ended_ns):
    """Audit candidate stage files before any success manifest is published."""
    if set(stages) != STAGES or started_ns > ended_ns:
        raise ValueError('invalid stage inventory or time interval')
    seen = set()
    for name, value in stages.items():
        if not isinstance(value, str) or not value or value.startswith('/'):
            raise ValueError(f'invalid stage path: {name}')
        parts = value.split('/')
        if any(part in ('', '.', '..') for part in parts):
            raise ValueError(f'invalid stage path: {name}')
        current = evidence
        for part in parts:
            current = current / part
            info = current.lstat()
            if stat.S_ISLNK(info.st_mode):
                raise ValueError(f'symlink in stage path: {name}')
        identity = (info.st_dev, info.st_ino)
        if (not stat.S_ISREG(info.st_mode) or info.st_size == 0 or
                info.st_nlink != 1 or identity in seen or
                not started_ns <= info.st_mtime_ns <= ended_ns):
            raise ValueError(f'invalid stage log: {name}')
        seen.add(identity)


def validate_evidence(value):
    if not value:
        raise ValueError('GEKKO_PASS_EVIDENCE is required')
    path = Path(value)
    if (not path.is_absolute() or value.startswith('//') or
            any(part in ('', '.', '..') for part in value.split('/')[1:])):
        raise ValueError('evidence path must be absolute without dot components')
    # lstat each component before resolving, including ancestors.
    current = Path('/')
    for part in path.parts[1:]:
        current = current / part
        if current.is_symlink():
            raise ValueError('symlink component in evidence path')
    raven = ROOT / '.raven'
    if not path.is_relative_to(raven) or path == raven:
        raise ValueError('evidence must be strictly under checkout .raven')
    if not path.is_dir() or any(path.iterdir()):
        raise ValueError('evidence must be an existing empty directory')
    return path


def run_stage(evidence, name, commands):
    """Execute commands in order and audit their output; retain failures in a fresh log."""
    log = evidence / (name + '.log')
    with log.open('x', encoding='utf-8') as stream:
        for command, required in commands:
            stream.write('command: ' + repr(command) + '\n')
            stream.flush()
            try:
                result = subprocess.run(command, cwd=ROOT, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, timeout=1200)
            except subprocess.TimeoutExpired as exc:
                output = exc.output or b''
                if isinstance(output, bytes):
                    output = output.decode('utf-8', errors='replace')
                stream.write(output + ('\n' if output and not output.endswith('\n') else ''))
                stream.write('exit: timeout (process terminated)\n')
                stream.flush()
                raise ValueError(f'{name} command timed out: {exc}') from exc
            except OSError as exc:
                stream.write('execution failed: ' + str(exc) + '\n')
                stream.write('exit: not started\n')
                raise ValueError(f'{name} command failed: {exc}') from exc
            output = result.stdout.decode('utf-8', errors='replace')
            stream.write(output + ('\n' if not output.endswith('\n') else ''))
            stream.write(f'exit: {result.returncode}\n')
            stream.flush()
            if result.returncode != 0:
                raise ValueError(f'{name} command exited {result.returncode}')
            if '-define:PIXEL_BUFFER_PASS_SEAMS=true' in command:
                private_output(output)
            for pattern in required:
                if not re.search(pattern, output, re.MULTILINE):
                    raise ValueError(f'{name} missing audited output: {pattern}')
    return log.name


def run_provenance(evidence):
    """Record tool versions and source fingerprints for this invocation."""
    log = run_stage(evidence, 'provenance', [
        (['mise', 'exec', '--', 'odin', 'version'], [r'\bodin\b']),
        (['mise', 'exec', '--', 'quint', '--version'], [r'\d+\.\d+']),
        (['mise', 'exec', '--', '.raven/raven', '--version'], [r'\S']),
    ])
    inventories = {name: fingerprint_tree(ROOT / name)
                   for name in ('gpu', 'pixel_buffer', 'gputest', 'vendor/raven')}
    (evidence / 'sources.json').write_text(json.dumps(inventories, sort_keys=True, indent=2) + '\n')
    return log


def unique_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate evidence field: {key}')
        result[key] = value
    return result


def audit_source_snapshot(evidence):
    """Reject altered, missing, or malformed source inventories."""
    path = evidence / 'sources.json'
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError('invalid source inventory file')
    recorded = json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique_fields)
    actual = {name: fingerprint_tree(ROOT / name)
              for name in ('gpu', 'pixel_buffer', 'gputest', 'vendor/raven')}
    if recorded != actual:
        raise ValueError('source inventory changed')


def declared_test_count(package):
    """Count unconditional @(test) declarations in one flat Odin test package."""
    total = 0
    for path in sorted((ROOT / package).glob('*_test.odin')):
        total += len(re.findall(r'^@\(test\)', path.read_text(encoding='utf-8'), re.MULTILINE))
    if total < 1:
        raise ValueError(f'no declared tests in {package}')
    return total


def finished_pattern(count):
    if count == 1:
        return r'^Finished 1 test in .+\. The test was successful\.$'
    return rf'^Finished {count} tests in .+\. All tests were successful\.$'


def run_lean(evidence):
    try:
        where = subprocess.run(['mise', 'where', 'github:leanprover/lean4'], cwd=ROOT,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    except OSError as exc:
        raise ValueError(f'lean toolchain not found via mise: {exc}') from exc
    lean = Path(where.stdout.decode('utf-8', errors='replace').strip()) / 'bin' / 'lean'
    if where.returncode != 0 or not lean.is_file():
        raise ValueError('lean toolchain not found via mise')
    os.environ['RAVEN_TOOL_LEAN'] = str(lean)
    commands = []
    for model in ('ScopedClip', 'PassLifetime'):
        path = f'pixel_buffer/pass/{model}.lean'
        commands.append((['mise', 'exec', '--', '.raven/raven', 'lean', 'prove', path],
                         [rf'^axiom audit ok: {re.escape(path)} \(\d+ declarations, [1-9]\d* theorems, only propext/Classical\.choice/Quot\.sound\)$']))
        commands.append((['mise', 'exec', '--', 'python', '-B',
                          'vendor/raven/lean-odin/audit_axioms.py', 'defs', path],
                         [rf'^definition audit ok: {re.escape(path)} \(\d+ declarations, only propext/Classical\.choice/Quot\.sound\)$']))
    return run_stage(evidence, 'lean', commands)


def run_vectors(evidence):
    return run_stage(evidence, 'vectors', [
        (['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/pass/lifetime/verify.py'],
         [r'^definition audit ok: pixel_buffer/pass/PassLifetime\.lean ',
          r'^debug 48300 lifetime vectors matched$', r'^speed 48300 lifetime vectors matched$',
          r'^23 retained end obligations detected and restored [0-9a-f]{64}$']),
        (['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/pass/lifetime/verify_scoped_clip.py'],
         [r'^debug \d+ scoped-clip vectors matched$', r'^speed \d+ scoped-clip vectors matched$'])])


def run_quint(evidence):
    """Run directed models before the extended witness and random checks."""
    commands = []
    models = {
        'scope': ('failureTest', 'borrowTest', 'rendererDamageTest', 'cellDamageTest'),
        'pool': ('parentTest', 'retryTest', 'discardTest', 'submitTest',
                 'rollbackTest', 'capacityEpochTest', 'acquireGateTest',
                 'importFailuresTest', 'epochExhaustionTest', 'generationExhaustionTest',
                 'identityReentryTest', 'foreignTicketTest', 'foreignRetirementTest',
                 'siblingFailureTest'),
        'two_pool': ('crossPoolTest', 'independentRetirementTest', 'peerInitRollbackTest',
                     'peerImportRollbackTest'),
        'scoped_two_pool': ('sharedScopeTest', 'foreignScopeTest', 'encodingPeerTest',
                            'pressureEpochTest', 'discardScopeTest', 'scopedRollbackTest',
                            'commandReuseTest', 'submittedDrawTest', 'immediateTerminalTest'),
        'scoped_pool': ('composedTest', 'poolEdgesTest', 'emptyInvalidTest',
                        'encodingFailureTest', 'sharedCommandTest'),
    }
    for model, tests in models.items():
        path = f'pixel_buffer/pass/lifetime/{model}.qnt'
        declared = re.findall(r'^  run (\w+)\s*=', (ROOT / path).read_text(), re.MULTILINE)
        if declared != list(tests):
            raise ValueError(f'{model} directed test inventory changed: {declared}')
        commands.append((['mise', 'exec', '--', '.raven/raven', 'quint', 'check', path], []))
        for test in tests:
            commands.append((['mise', 'exec', '--', 'quint', 'test', path,
                              '--backend', 'rust', '--seed', '41', '--match',
                              f'^{test}$', '--max-samples', '1'],
                             [rf'^\s*ok {re.escape(test)} passed 1 test\(s\)\s*$',
                              r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$']))
    return run_stage(evidence, 'quint', commands)


def run_two_pool_witness(evidence):
    """Exercise the two-pool production witness; this is not trace replay."""
    binary = str(evidence / 'two-pool-witness')
    return run_stage(evidence, 'two-pool-witness', [
        (['mise', 'exec', '--', 'odin', 'build',
          'pixel_buffer/pass/lifetime/two_pool_consumer', '-vet', '-strict-style',
          '-warnings-as-errors', '-out:' + binary], []),
        ([binary], [r'^two-pool directed production witness: 18 transitions$'])])


def run_scoped_pool_witness(evidence):
    """Check the fixed scope/pool witness in both builds, not trace replay."""
    commands = []
    for mode, flag in (('debug', '-debug'), ('speed', '-o:speed')):
        binary = str(evidence / ('scoped-pool-' + mode))
        commands.extend([
            (['mise', 'exec', '--', 'odin', 'build',
              'pixel_buffer/pass/lifetime/scoped_pool_consumer', flag,
              '-vet', '-strict-style', '-warnings-as-errors', '-out:' + binary], []),
            ([binary], [r'^scoped pool production witness: 77 checks$']),
        ])
    return run_stage(evidence, 'scoped-pool-witness', commands)


def run_scoped_empty(evidence):
    """Run the empty-parent invalid-ticket directed model case independently."""
    path = 'pixel_buffer/pass/lifetime/scoped_pool.qnt'
    return run_stage(evidence, 'scoped-empty', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^emptyInvalidTest$', '--max-samples', '1'],
         [r'^\s*ok emptyInvalidTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_edges(evidence):
    """Run the directed scope/pool failure and retirement model scenario."""
    path = 'pixel_buffer/pass/lifetime/scoped_pool.qnt'
    return run_stage(evidence, 'scoped-edges', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^poolEdgesTest$', '--max-samples', '1'],
         [r'^\s*ok poolEdgesTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_shared(evidence):
    """Check the shared-command sibling retirement scenario on Rust Quint."""
    path = 'pixel_buffer/pass/lifetime/scoped_pool.qnt'
    return run_stage(evidence, 'scoped-shared', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^sharedCommandTest$', '--max-samples', '1'],
         [r'^\s*ok sharedCommandTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_peer(evidence):
    """Independently audit the cross-pool encoding-failure scenario."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-peer', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^encodingPeerTest$', '--max-samples', '1'],
         [r'^\s*ok encodingPeerTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_pressure(evidence):
    """Audit capacity, epoch and stale-ticket behavior with the Rust model."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-pressure', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^pressureEpochTest$', '--max-samples', '1'],
         [r'^\s*ok pressureEpochTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_discard(evidence):
    """Audit definite discard and reverse retirement in the Rust model."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-discard', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^discardScopeTest$', '--max-samples', '1'],
         [r'^\s*ok discardScopeTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_rollback(evidence):
    """Audit peer-held initialization and import rollback on the Rust model."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-rollback', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^scopedRollbackTest$', '--max-samples', '1'],
         [r'^\s*ok scopedRollbackTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_reuse(evidence):
    """Audit command reuse after retirement in the Rust model."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-reuse', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^commandReuseTest$', '--max-samples', '1'],
         [r'^\s*ok commandReuseTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_submitted(evidence):
    """Audit visible and clipped draws after shared-command submission."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-submitted', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^submittedDrawTest$', '--max-samples', '1'],
         [r'^\s*ok submittedDrawTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_immediate(evidence):
    """Audit commands first observed terminal and reverse sibling retirement."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-immediate', [
        (['mise', 'exec', '--', 'quint', 'test', path, '--backend', 'rust',
          '--seed', '41', '--match', '^immediateTerminalTest$', '--max-samples', '1'],
         [r'^\s*ok immediateTerminalTest passed 1 test\(s\)\s*$',
          r'^\s*1 passing \([0-9]+(?:ms|s)\)\s*$'])])


def run_scoped_random(evidence):
    """Check scoped/pool invariants over reproducible randomized interleavings.

    This checks the model only; it does not establish production replay.
    """
    path = 'pixel_buffer/pass/lifetime/scoped_pool.qnt'
    commands = []
    for seed in ('41', '73'):
        commands.append((['mise', 'exec', '--', 'quint', 'run', path,
                          '--backend', 'rust', '--init', 'init', '--step', 'step',
                          '--invariant', 'safe', '--seed', seed,
                          '--max-samples', '100', '--max-steps', '50'],
                         [r'^\[ok\] No violation found \(',
                          r'^Checked invariants: safe$',
                          r'^Trace length statistics: max=51, min=51, average=51\.00$']))
    return run_stage(evidence, 'scoped-random', commands)


def run_scoped_two_pool_random(evidence):
    """Check the composed two-pool safety invariant on both replay seeds."""
    path = 'pixel_buffer/pass/lifetime/scoped_two_pool.qnt'
    return run_stage(evidence, 'scoped-two-pool-random', [
        (['mise', 'exec', '--', 'quint', 'run', path, '--backend', 'rust',
          '--init', 'init', '--step', 'step', '--invariant', 'safe', '--seed', seed,
          '--max-samples', '100', '--max-steps', '50'],
         [r'^\[ok\] No violation found \(', r'^Checked invariants: safe$',
          r'^Trace length statistics: max=51, min=51, average=51\.00$'])
        for seed in ('41', '73')])


def run_two_pool_random(evidence):
    """Replay the named witness and both random seeds on production decisions."""
    return run_stage(evidence, 'two-pool-random', [
        (['mise', 'exec', '--', 'python', '-B',
          'pixel_buffer/pass/lifetime/verify_dual.py'],
         [r'^two-pool production replay passed 204 traces and 10063 transitions in debug and speed$'])])


def run_replay(evidence):
    """Run scope and pool decision replays; native coverage remains open."""
    return run_stage(evidence, 'replay', [
        (['mise', 'exec', '--', 'python', '-B',
          'pixel_buffer/pass/lifetime/verify_traces.py'],
         [r'^scope replay passed in debug and speed$',
          r'^borrowTest step 12 stale serial rejected and restored$']),
        (['mise', 'exec', '--', 'python', '-B',
          'pixel_buffer/pass/lifetime/verify_pool.py'],
         [r'^pool replay passed in debug and speed$']),
        (['mise', 'exec', '--', 'python', '-B',
          'pixel_buffer/pass/lifetime/verify_scoped.py'],
         [r'^scoped pool replay passed in debug and speed$']),
        (['mise', 'exec', '--', 'python', '-B',
          'pixel_buffer/pass/lifetime/verify_scoped_dual.py'],
         [r'^scoped two-pool replay passed in debug and speed$'])])


PRIVATE_CASES = ('pre_issue_sibling', 'open_nil_descriptor', 'open_attachment_mismatch',
                 'open_nil_encoder', 'open_foreign_encoder', 'capability_zero_observation',
                 'exit_damage_callbacks', 'empty_parent_precedence',
                 'simultaneous_observe_faults', 'serial_exhaustion')


def private_output(output):
    cases = [line for line in output.splitlines() if line.startswith('PASS_CASE')]
    if cases != ['PASS_CASE ' + name for name in PRIVATE_CASES]:
        raise ValueError(f'unexpected private main-thread records: {cases}')
    if len(re.findall(r'^Finished ', output, re.M)) != 1 or re.search(
            r'(?i)\b(?:skipped|leaked|panic)\b|\[ERROR\]|Metal API Validation Error|bad free', output):
        raise ValueError('private main-thread test failure')


def run_mode(evidence, mode, flag):
    build = evidence / (mode + '-build')
    build.mkdir()
    flags = [flag, '-vet', '-strict-style', '-warnings-as-errors',
             '-define:ODIN_TEST_THREADS=1', '-define:ODIN_TEST_TRACK_MEMORY=true',
             '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true']
    return run_stage(evidence, mode, [
        (['mise', 'exec', '--', 'odin', 'test', 'pixel_buffer/decisions', *flags,
          '-out:' + str(build / 'decisions')],
         [r'Memory tracking is enabled\.',
          finished_pattern(declared_test_count('pixel_buffer/decisions'))]),
        (['env', 'MTL_DEBUG_LAYER=1', 'MTL_SHADER_VALIDATION=1',
          'mise', 'exec', '--', 'odin', 'test', 'gpu', *flags,
          '-out:' + str(build / 'gpu')],
         [r'Memory tracking is enabled\.',
          finished_pattern(declared_test_count('gpu'))]),
        (['env', 'MTL_DEBUG_LAYER=1', 'MTL_SHADER_VALIDATION=1',
          'mise', 'exec', '--', 'odin', 'test', 'pixel_buffer', *flags, '-out:' + str(build / 'private'),
          '-define:ODIN_TEST_INLINE=true', '-define:PIXEL_BUFFER_PASS_SEAMS=true',
          '-define:ODIN_TEST_NAMES=gekko_pixel_buffer.test_pass_private'],
         [r'Memory tracking is enabled\.', r'Starting test runner inline',
          r'Metal API Validation Enabled', r'Metal GPU Validation Enabled',
          r'^Finished 1 test in .+\. The test was successful\.$'])])


def run_python_tests(evidence):
    """Execute the verdict-parser and evidence-audit unit suites (108 tests)."""
    return run_stage(evidence, 'python', [
        (['mise', 'exec', '--', 'python', '-B', '-m', 'unittest', 'discover',
          '-s', 'pixel_buffer/pass', '-p', 'test_*.py'],
         [r'^Ran 85 tests in [0-9.]+s$', r'^OK$']),
        (['mise', 'exec', '--', 'python', '-B', '-m', 'unittest', 'discover',
          '-s', 'pixel_buffer/pass/lifetime', '-p', 'test_*.py'],
         [r'^Ran 24 tests in [0-9.]+s$', r'^OK$'])])


def run_debug(evidence):
    return run_mode(evidence, 'debug', '-debug')


def run_speed(evidence):
    return run_mode(evidence, 'speed', '-o:speed')


def run_deps(evidence):
    """Check production closures, binary linkage and external visibility."""
    helper = '.agents/skills/odin-package-design/scripts/deps.py'
    commands = []
    for entry, required in (
        ('pixel_buffer/decisions', ('pixel_buffer/decisions',)),
        ('pixel_buffer/pass/lifetime/pool_replay',
         ('pixel_buffer/pass/lifetime/pool_replay', 'pixel_buffer/decisions',
          'vendor/raven/quint-odin')),
    ):
        command = ['mise', 'exec', '--', 'python', '-B', helper, entry,
                   '--forbid-tests-under', '.']
        for path in required:
            command.extend(('--require', path))
        for path in ('gpu', 'metal', 'gputest', 'window', 'ui'):
            command.extend(('--forbid', path))
        commands.append((command, [rf'^{re.escape(path)}$' for path in required]))
    commands.append((['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/pass/boundaries.py'],
                     [r'^Scoped pass closures, linked libraries and private names verified$']))
    return run_stage(evidence, 'deps', commands)


def run_native(evidence):
    """Require validated render, lifetime and readback evidence in both modes."""
    return run_stage(evidence, 'native', [
        (['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/pass/native_controls.py',
          'native', str(evidence / 'native-artifacts')],
         [r'^debug run exit=0$', r'^speed run exit=0$', r'^native debug and speed verified$'])])


def run_mutations(evidence):
    """Require pristine, designated failure and byte-restored native controls."""
    return run_stage(evidence, 'mutations', [
        (['mise', 'exec', '--', 'python', '-B',
          'pixel_buffer/pass/lifetime/verify.py', '--mutations-only'],
         [r'^definition audit ok: pixel_buffer/pass/PassLifetime\.lean ',
          r'^parent-window exact mismatch and restored baseline verified$',
          r'^source-origin exact mismatch and restored baseline verified$',
          r'^visible-retry exact mismatch and restored baseline verified$',
          r'^Lean takeEnd: no_double_end and balanced rejected, restored proof passed$',
          r'^23 retained end obligations detected and restored [0-9a-f]{64}$']),
        (['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/pass/native_controls.py',
          'controls', str(evidence / 'pixel-controls')],
         [r'^overlap exact mismatch and restored pixels verified$',
          r'^restore exact mismatch and restored pixels verified$',
          r'^order exact mismatch and restored pixels verified$'])])


def audit_benchmark(directory, started):
    """Reconstruct the serialized report from fresh independent accounting and timing logs."""
    if not stat.S_ISDIR(directory.lstat().st_mode):
        raise ValueError('invalid benchmark directory')
    for name in ('true.log', 'false.log', 'true.err', 'false.err', 'report.json'):
        info = (directory / name).lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or
                info.st_mtime_ns < started or (info.st_size == 0) != name.endswith('.err')):
            raise ValueError(f'invalid benchmark artifact: {name}')
    spec = importlib.util.spec_from_file_location(
        'pass_report', Path(__file__).with_name('benchmark') / 'report.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    try:
        result = module.report(directory / 'true.log', directory / 'false.log')
    except StopIteration as exc:
        raise ValueError('truncated benchmark stream') from exc
    expected = json.dumps(result, indent=2, allow_nan=False) + '\n'
    if (directory / 'report.json').read_bytes() != expected.encode():
        raise ValueError('benchmark report differs from raw streams')


def run_benchmark(evidence):
    directory = evidence / 'benchmark-artifacts'
    started = time.time_ns()
    log = run_stage(evidence, 'benchmark', [
        (['mise', 'exec', '--', 'sh', 'pixel_buffer/pass/benchmark/run.sh', str(directory)],
         [r'^baseline, 20 rejected mutations and restored baseline passed$',
          r'^benchmark streams audited and mutation controls passed$'])])
    audit_benchmark(directory, started)
    return log


def audit_parent_results(stages, read_record):
    import region_evidence
    for stage, path in stages.items():
        region_evidence.audit(stage, read_record(path))


def audit_render_results(evidence, started):
    import native_controls
    native = evidence / 'native-artifacts'
    controls = evidence / 'pixel-controls'
    for folder in (native, controls):
        if not stat.S_ISDIR(folder.lstat().st_mode):
            raise ValueError('invalid native artifact directory')
    device = native_controls.audit_saved(native, 'debug')
    if native_controls.audit_saved(native, 'speed') != device:
        raise ValueError('native devices differ')
    for case in native_controls.CASES:
        for suffix in ('-before', '', '-restored'):
            if native_controls.audit_saved(controls, case + suffix, None if suffix else case) != device:
                raise ValueError('pixel control device differs')
    audit_benchmark(evidence / 'benchmark-artifacts', started)


def run_parent(evidence):
    """Run the unchanged region verifier and independently audit its evidence."""
    parent_evidence = evidence / 'parent-region'
    parent_evidence.mkdir()
    log = evidence / 'parent.log'
    command = ['mise', 'exec', '--', 'python', '-B', 'pixel_buffer/region/check.py']
    started = time.time_ns()
    with log.open('x', encoding='utf-8') as stream:
        stream.write('command: ' + repr(command) + '\n')
        stream.write('RIELA_VIDEO_EVIDENCE: ' + str(parent_evidence) + '\n')
        stream.flush()
        try:
            result = subprocess.run(command, cwd=ROOT, env={**os.environ, 'RIELA_VIDEO_EVIDENCE': str(parent_evidence)},
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=7200)
        except (OSError, subprocess.TimeoutExpired) as exc:
            stream.write('execution failed: ' + str(exc) + '\n')
            raise ValueError(f'parent command failed: {exc}') from exc
        output = result.stdout.decode('utf-8', errors='replace')
        stream.write(output + ('\n' if not output.endswith('\n') else ''))
        stream.write(f'exit: {result.returncode}\n')
        stream.flush()
        if result.returncode:
            raise ValueError(f'parent command exited {result.returncode}')
        try:
            ended = time.time_ns()

            def read_record(name):
                path = parent_evidence / name
                info = path.lstat()
                if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or
                        not started <= info.st_mtime_ns <= ended):
                    raise ValueError(f'invalid parent record: {name}')
                return path.read_text(encoding='utf-8')

            manifest = json.loads(read_record('manifest.json'), object_pairs_hook=unique_fields)
            if (not isinstance(manifest, dict) or manifest.get('complete') is not True or
                    manifest.get('failures') != [] or manifest.get('skipped') != [] or
                    not isinstance(manifest.get('stages'), dict)):
                raise ValueError('incomplete parent manifest')
            validate_stage_logs(parent_evidence, manifest['stages'], started, ended)
            folders = {'lean': 'vectors/', 'vectors': 'vectors/', 'quint': 'traces/',
                       'replay': 'traces/', 'benchmark': 'benchmark/', 'native': 'native/'}
            if manifest['stages'] != {stage: folders.get(stage, '') + stage + '.log' for stage in STAGES}:
                raise ValueError('unexpected parent log names')
            controls = read_record('controls.log')
            if (len(re.findall(r'^Ran ', controls, re.M)) != 1 or not re.search(
                    r'^Ran 24 tests in [0-9.]+s\n\nOK\n exit 0 seconds [0-9.]+\n\Z', controls, re.M)):
                raise ValueError('parent region controls did not pass cleanly')
            recorded = json.loads(read_record('sources.json'), object_pairs_hook=unique_fields)
            actual = {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest()
                      for p in sorted((ROOT / 'pixel_buffer').rglob('*'))
                      if p.suffix in {'.odin', '.lean', '.qnt', '.metal', '.py'}}
            if recorded != actual:
                raise ValueError('parent source inventory mismatch')
            audit_parent_results(manifest['stages'], read_record)
        except (OSError, ValueError, TypeError, KeyError, IndexError) as exc:
            stream.write('audit failed: ' + str(exc) + '\n')
            raise ValueError(f'parent evidence audit failed: {exc}') from exc
        stream.write('parent manifest, stage logs and source inventory audited\n')
    return log.name


def validate_runner_log(evidence, name, value, started_ns):
    """Reject absent, stale, aliased, or misnamed runner output immediately."""
    if value != name + '.log':
        raise ValueError(f'{name} returned an invalid log path')
    path = evidence / value
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or
            info.st_size == 0 or info.st_mtime_ns < started_ns):
        raise ValueError(f'{name} returned an invalid or stale log')
    if not path.read_text(encoding='utf-8').strip():
        raise ValueError(f'{name} returned an empty log')
    return value


def publish_manifest(evidence, stages, started_ns, ended_ns):
    """Publish only audited, fresh evidence, without replacing an existing file."""
    validate_stage_logs(evidence, stages, started_ns, ended_ns)
    audit_source_snapshot(evidence)
    partial = evidence / 'manifest.partial'
    manifest = evidence / 'manifest.json'
    payload = {'complete': True, 'failures': [], 'skipped': [], 'stages': stages}
    created = False
    try:
        with partial.open('x', encoding='utf-8') as stream:
            created = True
            json.dump(payload, stream, sort_keys=True, indent=2)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
        # A hard link publishes atomically and refuses to overwrite an existing
        # manifest, including a symlink. Both names reside in the same directory.
        os.link(partial, manifest)
    finally:
        if created:
            partial.unlink()


def isolated_scratch(evidence=None):
    """Resolve the checkout build root and point TMPDIR/TMP/TEMP at one private run dir."""
    base = subprocess.check_output([sys.executable, '-B', 'scripts/odin_paths.py'],
                                   cwd=ROOT, text=True).strip()
    try:
        scratch = Path(tempfile.mkdtemp(prefix='run.', dir=base))
    except OSError:
        if evidence is None:
            raise
        scratch = Path(tempfile.mkdtemp(prefix='run.', dir=evidence))
    os.environ.update(TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
    return scratch


def main():
    evidence = None
    scratch = None
    try:
        evidence = validate_evidence(os.environ.get('GEKKO_PASS_EVIDENCE'))
        scratch = isolated_scratch(evidence)
        started = time.time_ns()
        print('pass verification: running provenance', file=sys.stderr, flush=True)
        validate_runner_log(evidence, 'provenance', run_provenance(evidence), started)
        audit_source_snapshot(evidence)
        runners = (('lean', run_lean), ('vectors', run_vectors), ('quint', run_quint),
                   ('two-pool-witness', run_two_pool_witness),
                   ('scoped-pool-witness', run_scoped_pool_witness),
                   ('scoped-empty', run_scoped_empty), ('scoped-edges', run_scoped_edges),
                   ('scoped-shared', run_scoped_shared), ('scoped-peer', run_scoped_peer),
                   ('scoped-pressure', run_scoped_pressure),
                   ('scoped-discard', run_scoped_discard),
                   ('scoped-rollback', run_scoped_rollback),
                   ('scoped-reuse', run_scoped_reuse),
                   ('scoped-submitted', run_scoped_submitted),
                   ('scoped-immediate', run_scoped_immediate),
                   ('scoped-random', run_scoped_random),
                   ('scoped-two-pool-random', run_scoped_two_pool_random),
                   ('two-pool-random', run_two_pool_random), ('replay', run_replay),
                   ('python', run_python_tests),
                   ('debug', run_debug), ('speed', run_speed), ('deps', run_deps),
                   ('native', run_native), ('mutations', run_mutations),
                   ('benchmark', run_benchmark), ('parent', run_parent))
        stages = {}
        for name, runner in runners:
            if name == 'parent':
                audit_source_snapshot(evidence)
                audit_render_results(evidence, started)
            print(f'pass verification: running {name}', file=sys.stderr, flush=True)
            result = runner(evidence)
            stages[name] = validate_runner_log(evidence, name, result, started)
        audit_render_results(evidence, started)
        publish_manifest(evidence, {name: stages[name] for name in STAGES},
                         started, time.time_ns())
        return 0
    except (OSError, ValueError) as exc:
        message = f'pass verification: FAIL: {exc}'
        if evidence is not None:
            (evidence / 'incomplete.log').write_text(message + '\n', encoding='utf-8')
        print(message, file=sys.stderr, flush=True)
        return 1
    finally:
        if scratch is not None:
            shutil.rmtree(scratch, ignore_errors=True)


if __name__ == '__main__':
    sys.exit(main())
