"""Verdicts of the negative controls and replay summaries of the check drivers.

A control counts only when the child failed for the intended reason. Every function here
is pure: it takes what the child produced and raises Reject otherwise, so that
scripts/test_gate_verdicts.py can feed it the faults it must refuse.
"""

import re


class Reject(Exception):
    pass


# ---- Lean: one changed theorem conclusion --------------------------------------------------

DECLARATION = re.compile(r"^(?:theorem|def|structure|inductive|end|namespace|/-)")


def theorem_count(path):
    count = len(re.findall(r"^\s*(?:(?:private|protected)\s+)?theorem\s+\S+", path.read_text(), re.M))
    if not count:
        raise Reject(f"{path}: no theorem declarations")
    return count


def theorem_span(text, theorem):
    """The 1-based first and last line of one theorem."""
    lines = text.splitlines()
    starts = [i for i, ln in enumerate(lines) if re.match(rf"theorem {theorem}\b", ln)]
    if len(starts) != 1:
        raise Reject(f"theorem {theorem}: found {len(starts)} declarations")
    end = starts[0] + 1
    while end < len(lines) and not DECLARATION.match(lines[end]):
        end += 1
    return starts[0] + 1, end


def mutate_conclusion(text, theorem, old, new):
    """`text` with `old` replaced by `new` once, inside `theorem` alone."""
    first, last = theorem_span(text, theorem)
    lines = text.splitlines(keepends=True)
    body = "".join(lines[first - 1:last])
    if body.count(old) != 1:
        raise Reject(f"theorem {theorem}: the conclusion {old!r} occurs {body.count(old)} times")
    return "".join(lines[:first - 1]) + body.replace(old, new) + "".join(lines[last:])


def lean_rejection(status, output, path, text, theorem):
    """`lean prove` of the mutated copy `path` (content `text`) failed only in `theorem`."""
    if status != 1:
        raise Reject(f"the prover must exit 1, not {status}")
    errors = re.findall(r"^(?:(.*?):(\d+):(\d+): )?(error(?:\([\w.]+\))?: [^\n]*)$", output, re.M)
    if len(errors) != 1:
        raise Reject(f"expected exactly one diagnostic, got {len(errors)}: {output[-300:]!r}")
    file, line, _, message = errors[0]
    first, last = theorem_span(text, theorem)
    if file != str(path):
        raise Reject(f"the diagnostic is in {file!r}, not {str(path)!r}")
    if not first <= int(line) <= last:
        raise Reject(f"line {line} is outside {theorem} (lines {first}..{last})")
    if message != "error: unsolved goals" or not re.search(r"^⊢ False$", output, re.M):
        raise Reject(f"not the refuted conclusion: {message!r}")


# ---- vectors: one changed admission decision -----------------------------------------------

def mutant_vectors(got, lean, parse_rows, trace, step, before, after):
    """The mutant answered every input of `lean`, and its first different decision is the
    designated request, where result `before` became `after`.

    `parse_rows` is the driver's strict parser: the trace, step, operation and four arguments,
    then the result code, with every column of the row present. It refuses any other line."""
    if len(got) != len(lean):
        raise Reject(f"the mutant printed {len(got)} rows, Lean {len(lean)}")
    mutant, model = parse_rows(got), parse_rows(lean)
    for number, (g, w) in enumerate(zip(mutant, model), 1):
        if g[:7] != w[:7]:
            raise Reject(f"row {number} answers another input: {got[number - 1]!r}")
    first = next((i for i, (g, w) in enumerate(zip(mutant, model)) if g != w), None)
    if first is None:
        raise Reject("the mutated production decision was not detected")
    g, w = mutant[first], model[first]
    if (w[0], int(w[1])) != (trace, step):
        raise Reject(f"first difference at {w[0]} row {w[1]}, not {trace} row {step}")
    if (int(w[7]), int(g[7])) != (before, after):
        raise Reject(f"{trace} row {step}: result {w[7]} to {g[7]}, not {before} to {after}")


# ---- ITF replay summaries and corrupted traces ---------------------------------------------

def replay_complete(output, steps_by_path):
    """One TRACE line per supplied path with one step per state after init, and one exact total.
    Every line naming a receipt must be a complete one."""
    seen, totals = {}, []
    for line in output.splitlines():
        if not re.search(r"\b(?:TRACE|REPLAY)\b", line):
            continue
        trace = re.fullmatch(r"TRACE (.+) steps=(\d+)", line)
        total = re.fullmatch(r"REPLAY traces=(\d+) steps=(\d+)", line)
        if total:
            totals.append(total.groups())
        elif trace:
            path, steps = trace.groups()
            if path in seen:
                raise Reject(f"duplicate TRACE line: {path}")
            seen[path] = int(steps)
        else:
            raise Reject(f"malformed receipt: {line!r}")
    if set(seen) != set(steps_by_path):
        raise Reject(f"TRACE lines: missing {sorted(set(steps_by_path) - set(seen))[:3]}, "
                     f"extra {sorted(set(seen) - set(steps_by_path))[:3]}")
    for path, steps in steps_by_path.items():
        if seen[path] != steps:
            raise Reject(f"{path}: replayed {seen[path]} of {steps} steps")
    want = (str(len(steps_by_path)), str(sum(steps_by_path.values())))
    if totals != [want]:
        raise Reject(f"expected one summary traces={want[0]} steps={want[1]}, got {totals}")


def corrupt_replay(status, output, path, step, field, model, production):
    """The replay compared the corrupted trace and refused exactly the changed value."""
    if status != 1:
        raise Reject(f"the replay must exit 1, not {status}")
    fields = re.findall(r"^  field (\w+): (.*)$", output, re.M)
    if fields != [(field, f"model {model}, production {production}")]:
        raise Reject(f"expected only {field}: model {model}, production {production}; got {fields}")
    rows = re.findall(r"^(.*) step (\d+) action \w+ expected ", output, re.M)
    if rows != [(str(path), str(step))]:
        raise Reject(f"expected the failure at {path} step {step}, got {rows}")


# ---- private hooks without their define ----------------------------------------------------

def hooks_absent(status, output, source, line, alias, names, cascade=()):
    """`odin check` refused each private hook name of module `alias` at `source`:`line` once, and
    printed nothing else but the fixture's own `cascade` errors, each at most once."""
    if status != 1:
        raise Reject(f"the compiler must exit 1, not {status}")
    errors = re.findall(r"^(?:(.*?)\((\d+):\d+\) )?((?:Syntax )?Error: [^\n]*)$", output, re.M)
    if not errors:
        raise Reject(f"no compiler diagnostic: {output[-300:]!r}")
    wanted = [f"Error: '{name}' is not declared by '{alias}'" for name in names]
    allowed = list(cascade)
    for file, at, message in errors:
        if not file.replace("\\", "/").endswith("/" + source) or int(at) != line:
            raise Reject(f"unrelated diagnostic: {file}({at}) {message}")
        message = message.rstrip()
        if message in wanted:
            wanted.remove(message)
        elif message in allowed:
            allowed.remove(message)
        else:
            raise Reject(f"unrelated or repeated diagnostic: {message!r}")
    if wanted:
        raise Reject(f"the compiler did not print {wanted}")


# ---- runtime test selection from one shared test binary ------------------------------------

def selection_argv(binary, package, names):
    """Run exactly `names` of `binary`. A test binary without -tests runs everything, so an
    empty selection is refused rather than passed on."""
    names = list(names)
    if not names or len(set(names)) != len(names) or not all(re.fullmatch(r"\w+", n) for n in names):
        raise Reject(f"test names must be distinct and nonempty: {names}")
    return [str(binary), "-tests:" + ",".join(f"{package}.{n}" for n in names)]


def tests_ran(output, names):
    """The binary knew every selected name and finished exactly that many tests."""
    if "No test found" in output:
        raise Reject(f"a selected test does not exist: {output[-300:]!r}")
    finished = re.findall(r"Finished (\d+) tests?", output)
    if finished != [str(len(names))]:
        raise Reject(f"expected {len(names)} tests to run, saw {finished}")


# ---- the GPU completion publishes through `finished` -----------------------------------------

def _body(text, name):
    m = re.search(rf"^{name} :: proc\b[^\n]*\{{\n(.*?)^\}}", text, re.M | re.S)
    if not m:
        raise Reject(f"procedure {name} not found")
    return re.sub(r"//[^\n]*", "", m.group(1))


def publication_audit(frame, tests, workers):
    """Source control of the handoff that a passing run cannot prove: `finished` is released
    last and acquired before any result, and the worker tests discharge it before they join.
    `workers` maps each worker test to its thread procedure."""
    increment = "intrinsics.atomic_add_explicit(&s.finished, 1, .Release)"
    record = _body(frame, "gpu_record").rstrip()
    if record.count("&s.finished") != 1 or not record.endswith(increment):
        raise Reject("gpu_record must end with the Release increment of finished")
    load = "intrinsics.atomic_load_explicit(&s.finished, .Acquire)"
    for name, first_result in (("gpu_stats_snapshot", "&s.completed"), ("gpu_outstanding", "&s.completed")):
        body = _body(frame, name)
        if body.count("&s.finished") != 1 or load not in body:
            raise Reject(f"{name} must load finished with Acquire")
        if first_result in body and body.index(load) > body.index(first_result):
            raise Reject(f"{name} reads a result before the Acquire load")
    # A worker that starts late is released and joined before anything reads what it writes.
    wait = _body(tests, "ind_await_worker")
    seen, allow, join, destroy = (wait.find(n) for n in ("p.main_synced = true", "sync.atomic_store(&p.worker_allow",
                                                         "thread.join(th)", "thread.destroy(th)"))
    if not (0 <= seen < allow < join < destroy and "p.main_synced = true" in wait[destroy:]):
        raise Reject("ind_await_worker must release, join and destroy a late worker before it reports it")
    for test, worker in workers.items():
        body = _body(tests, worker)
        allow, late, done = (body.find(n) for n in ("&p.worker_allow", "p.worker_late =", "gpu_record("))
        if not 0 <= allow < late < done:
            raise Reject(f"{worker} must write the late payload after it is allowed and before gpu_record")
        body = _body(tests, test)
        store, progress, join = (body.find(n) for n in
                                 ("sync.atomic_store(&p.worker_allow", "done := retirement_progress(", "thread.join("))
        waited, mid = (body.find(n) for n in ("if !ind_await_worker(", "mid := retirement_progress("))
        if not 0 <= waited < mid:
            raise Reject(f"{test} must wait for the worker's start before its first progress turn")
        if not 0 <= store < progress < join:
            raise Reject(f"{test} must discharge by progress before it joins")
        if "p.late_seen_at_release" not in body[join:]:
            raise Reject(f"{test} must check the late payload seen by release")


RETAINED_WORKERS = {
    "retained_independent_concurrent_worker_last_access": "ind_worker_main",
    "retained_independent_concurrent_worker_gpu_error_discharge": "ind_worker_error_main",
}


BACKDROP_MUTATIONS = {
    'alpha': ('backdrop', 'arithmetic_bounds_and_bytes'),
    'ownership': ('backdrop', 'setup_plans_and_snapshot'),
    'protocol': ('window', 'backdrop_alpha_text_client_class_ime_round_trip'),
    'snapshot-gate': ('backdrop', 'snapshot_gate_counterexamples'),
    'blend-rejection': ('backdrop', 'blend_rejection_counterexamples'),
    'byte-round': ('backdrop', 'byte_oracle_ties_and_bounds'),
    'darwin-alpha': ('window', 'backdrop_darwin_layer_flags_and_solid_backing'),
    'darwin-ownership': ('window', 'backdrop_darwin_blurred_hierarchy_downgrade_and_token_unwind'),
}


def check_backdrop_mutations(directory):
    """Require an actual assertion failure, even when the controls script reports success."""
    events = (directory / 'controls.log').read_text().splitlines()
    cursor = -1
    counts = {}

    def report(package, label, status, target=None):
        nonlocal cursor
        entries = [(i, line) for i, line in enumerate(events) if line.startswith(label + ': exit ')]
        if len(entries) != 1 or entries[0][0] <= cursor or entries[0][1] != f'{label}: exit {status}':
            raise ValueError(f'missing, ambiguous or unexpected exit for {label}')
        cursor = entries[0][0]
        assertion = re.compile(r'^\[ERROR\] [^\n]*? \[\w+_test\.odin:\d+:' + re.escape(target) + r'\(\)\] ') if target else None
        found = False
        summaries = []
        with (directory / (label + '.log')).open() as stream:
            for line in stream:
                if line.startswith('Finished '):
                    summaries.append(line.rstrip('\n'))
                elif assertion and not found and assertion.match(line):
                    found = True
        if target and not found:
            raise ValueError(f'missing assertion failure in {target}')
        ending = r'[1-9]\d* tests? failed\.' if status else r'All tests were successful\.'
        if len(summaries) != 1 or not re.fullmatch(r'Finished [1-9]\d* tests? in .+\. ' + ending, summaries[0]):
            raise ValueError(f'invalid test summary for {label}')
        count = int(summaries[0].split()[1])
        if counts.setdefault(package, count) != count:
            raise ValueError(f'test count changed for {label}')

    for package in ('backdrop', 'window'):
        report(package, 'staged-baseline-' + package, 0)
    for name, (package, target) in BACKDROP_MUTATIONS.items():
        report(package, name + '-mutation-mutated', 1, target)
        report(package, name + '-mutation-restored', 0)
