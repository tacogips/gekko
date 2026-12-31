"""Run independent command checks and only admit evidence for unchanged inputs."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from raven_workflow import prepare_raven
from raven_workflow import snapshot, unchanged
import formal_part
import odin_build
import check_modes  # noqa: E402

PKG = 'text/boundaries'
DESIGN = ('design.md', 'Caret.lean', 'boundary.qnt')
INPUTS = ('pixel_buffer', 'window', 'scene_paint', 'ui', 'text', 'gpu', 'metal', 'gputest', 'vendor/raven', 'scripts', 'mise.toml',
          '.agents/skills/odin-package-design', '.riela/workflows/caret-boundaries')
# The files that fix the proof tools: the pinned versions, the prover binary and its audit helper.
TOOLS = ('mise.toml', 'bin/raven', 'vendor/raven/lean-odin/Audit.lean')
# Local mise files that could select other tools than the pinned mise.toml.
MISE_OVERRIDES = ('mise.local.toml', '.mise.toml', '.mise.local.toml', '.tool-versions',
                  '.mise/config.toml', 'mise/config.toml', '.config/mise.toml')
# Inherited variables that would give Raven other tools or imports than the stamp records.
INHERITED = re.compile(r'RAVEN_TOOL_\w+|RAVEN_LEAN_(?:SRC|OLEAN)|RAVEN_RUNNER_BIN|LEAN_(?:PATH|SYSROOT)'
                       r'|PYTHON(?:PATH|HOME)|MISE_(?:\w+_VERSION|ENV|CONFIG_FILE'
                       r'|OVERRIDE_(?:CONFIG|TOOL_VERSIONS)_FILENAMES)')
# The tools Raven and the audit run with, pinned by absolute path after mise has configured them.
PINNED = ('lean', 'quint', 'python')
IMPORT = r'^\s*(?:public\s+)?(?:meta\s+)?import\s+(?:all\s+)?([A-Za-z0-9_.]+)'


def digest(name):
    """The content of one input of the proof. A missing input never counts as evidence."""
    path = ROOT / name
    if not path.is_file():
        raise ValueError(f'missing proof input {name}, repeat the proof gate')
    return hashlib.sha256(path.read_bytes()).hexdigest()


def contract():
    return {name: digest(f'{PKG}/{name}') for name in DESIGN}


def imports():
    """The local modules that the proof builds and audits, found as Raven finds them."""
    found, pending = {}, [f'{PKG}/{DESIGN[1]}']
    while pending:
        text = (ROOT / pending.pop()).read_text()
        for module in re.findall(IMPORT, text, re.M):
            name = module.replace('.', '/') + '.lean'
            # A module without a local directory belongs to the Lean distribution.
            if name not in found and ('/' in name and (ROOT / name.split('/')[0]).is_dir()
                                      or (ROOT / name).is_file()):
                found[name] = digest(name)
                pending.append(name)
    return found


def filtered(env):
    return {key: value for key, value in env.items() if not INHERITED.fullmatch(key)}


def effective_environment():
    """The environment a command gets once mise has applied its configuration, without the
    overrides that configuration restored, and with Raven's tools and import root pinned.
    Commands run with it directly, so mise cannot expand it again."""
    result = subprocess.run(['mise', 'exec', '--', '/usr/bin/env', '-0'], cwd=ROOT, text=True,
                            env={**filtered(os.environ), 'MISE_JOBS': '1'},
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5400)
    if result.returncode:
        raise ValueError('cannot resolve the tool environment: ' + result.stderr)
    env = filtered(dict(entry.split('=', 1) for entry in result.stdout.split('\0') if '=' in entry))
    for name in PINNED:
        path = shutil.which(name, path=env.get('PATH', ''))
        if not path:
            raise ValueError(f'missing tool {name}, repeat the proof gate')
        env['RAVEN_TOOL_' + name.upper()] = os.path.realpath(path)
    env['RAVEN_LEAN_SRC'] = str(ROOT)
    return env


def evidence(env):
    """What a successful proof gate vouches for: the design files, the sources they import
    and the tools that judged them."""
    tools = {name: digest(name) for name in TOOLS}
    tools.update({name: digest(name) for name in MISE_OVERRIDES if (ROOT / name).is_file()})
    for name in PINNED:
        path = env['RAVEN_TOOL_' + name.upper()]
        # An absolute name replaces ROOT, so this hashes the pinned executable itself.
        tools['tool ' + name] = [path, digest(path)]
    return dict(contract=contract(), imports=imports(), tools=tools)


def same_evidence(inputs, env):
    """Imported sources may lie outside the snapshot."""
    if evidence(env) != inputs:
        raise ValueError('proof inputs changed during the stage, repeat the proof gate')


def run(log, command, required=None, pinned=None, **extra):
    """Run with the `pinned` effective environment, or else through mise."""
    command = odin_build.shared(command, ROOT)
    print('$', *command, file=log, flush=True)
    if pinned is None:
        argv, env = ['mise', 'exec', '--', *command], filtered(os.environ)
    else:
        argv, env = list(command), pinned
        if argv[0] == 'python':
            argv[0] = pinned['RAVEN_TOOL_PYTHON']
    result = subprocess.run(argv, text=True, cwd=ROOT,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            env={**env, **extra, 'MISE_JOBS':'1', 'MTL_DEBUG_LAYER':'1'}, timeout=5400)
    print(result.stdout, file=log)
    print('exit', result.returncode, file=log, flush=True)
    if re.search(r'(?i)failed assertion|command buffer error|metal validation error', result.stdout):
        raise ValueError('Metal validation diagnostic')
    if result.returncode or (required and len(re.findall(required, result.stdout, re.M)) != 1):
        raise ValueError(f'failed command or missing evidence: {command}, {required}')

    return result.stdout


def verify(base, log, prove, text_tested=False, *, formal=True):
    """`prove` runs the proof and boundary check and records them. Otherwise that record is
    required and reused; `text_tested` says the caller's task already ran `test:text`."""
    stamp = base / 'caret-boundaries-contract.json'
    if prove:
        stamp.unlink(missing_ok=True)
    before = snapshot(ROOT, INPUTS)
    env = effective_environment()
    inputs = evidence(env)
    print('Tools', {name: inputs['tools']['tool ' + name][0] for name in PINNED}, file=log)
    if not prove:
        if stamp.is_symlink():
            raise ValueError('the proof record is a link, repeat the proof gate')
        recorded = json.loads(stamp.read_text())
        if recorded.get('contract') != inputs['contract']:
            raise ValueError('contract changed since proof gate, repeat design and review')
        if recorded.get('imports') != inputs['imports']:
            raise ValueError('imported proof source changed since proof gate, repeat the proof gate')
        if recorded.get('tools') != inputs['tools']:
            raise ValueError('tools changed since proof gate, repeat the proof gate')
    out = Path(tempfile.mkdtemp(dir=base, prefix='caret-boundaries.'))
    print('Evidence', out, file=log, flush=True)
    raven = 'bin/raven'
    source = PKG + '/' + DESIGN[1]
    if prove:
        if formal:
            run(log, [raven, 'lean', 'prove', source],
                r'^axiom audit ok: ' + re.escape(source) + r' .*\b[1-9]\d* theorems?\b', pinned=env)
            run(log, [raven, 'quint', 'check', PKG+'/boundary.qnt'], pinned=env)
        else:
            print('proofs left to verify:formal', file=log, flush=True)
        unchanged(before, snapshot(ROOT, INPUTS))
        same_evidence(inputs, env)
        tmp = out / 'contract.json'
        tmp.write_text(json.dumps(inputs))
        tmp.replace(stamp)
        return
    for name in ('implementation.md', 'tests.md', 'design-review.md'):
        if not (ROOT / PKG / name).read_text().strip():
            raise ValueError('missing ' + name)
    if not text_tested:
        run(log, ['mise', 'run', 'test:text'])
    for mode in check_modes.modes():
        run(log, ['odin', 'test', 'text', '-o:'+mode, '-define:ODIN_TEST_THREADS=1',
                  '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-out:'+str(out/('unit-'+mode))],
            r'^Finished [1-9]\d* tests? in .*All tests were successful\.', pinned=env)
        run(log, ['odin', 'run', PKG+'/consumer', '-vet', '-o:'+mode,
                  '-out:'+str(out/('consumer-'+mode))],
            r'^CARET_EQUIVALENT cases=[1-9]\d{2,} leaks=0 bad_frees=0$', pinned=env)
    if formal:
        run(log, [raven, 'quint', 'test', PKG+'/boundary.qnt', 'safe', '100', '60', '12345'],
            r'^Replayed 100 traces$', pinned=env, RAVEN_RUNNER=PKG+'/replay')
    else:
        formal_part.replayed(PKG+'/boundary.qnt', PKG+'/replay', samples=1000, traces=1000)
    run(log, ['python', '-B', PKG+'/check.py', str(out/'controls')], r'^CARET_BOUNDARIES_OK$', pinned=env)
    unchanged(before, snapshot(ROOT, INPUTS))
    same_evidence(inputs, env)


def main(prove):
    os.chdir(ROOT)
    result = dict(passed=False)
    try:
        base, build = prepare_raven()

        path = base / ('caret-boundaries-prove.log' if prove else 'caret-boundaries-verify.log')
        result['log'] = str(path)
        with path.open('w') as log:
            print(build, file=log)
            try:
                verify(base, log, prove)
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                print('FAIL', exc, file=log)
                raise
        result['passed'] = True
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        result['error'] = str(exc)
    print(json.dumps(result))


if __name__ == '__main__':
    main('--prove' in sys.argv)
