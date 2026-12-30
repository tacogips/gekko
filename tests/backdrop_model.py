"""Check every window appearance and its rollback prefixes with Quint.

Run from the checkout root via mise exec -- python -B tests/backdrop_model.py.
The production specification stays unchanged. All output goes to Raven home.
Veil cannot translate the backdrop's shared state updates at the pinned revision.
The graph check still uses TLC with Java scoped to that command.
"""
from pathlib import Path
import hashlib
import itertools
import os
import re
import subprocess
import tempfile


def witnesses():
    for title, support, reduced, request in itertools.product(range(2), range(2), range(2), range(3)):
        key = request + 3 * reduced + 6 * support + 12 * title
        fallback = 1 if reduced and request else 2 if request == 2 and not support else 0
        mode = 0 if fallback else request
        chrome = 0 if fallback else title
        count = (3, 5, 7)[mode]
        prefix = f"init.then(start({key})).expect(safe and plan == {mode} and reason == {fallback} and chrome == {chrome})"
        for acquired in range(count + 1):
            take = prefix + ".then(takeNext).expect(safe)" * acquired
            take += f".expect(phase == 1 and committed == 0 and got == {acquired})"
            # Even the last attachment can be rolled back before tracking
            # succeeds. Publication is a distinct, explicit transition.
            endings = {"fail": ".then(reject).expect(committed == 0)"}
            if acquired == count:
                commit = ".then(commitInstall).expect(safe and phase == 2 and committed == 1)"
                endings.update(late=commit + ".then(reject)", close=commit + ".then(stop(0))",
                               native=commit + ".then(stop(1))")
                if mode:
                    endings["reduce"] = commit + ".then(reduceNow).expect(safe and mode == 0 and chrome == 0 and reason == 1).then(stop(0))"
            for name, end in endings.items():
                closes = int(acquired > 0 and name != "native")
                published = int(name != "fail")
                drop = ".then(dropNext).expect(safe)" * acquired
                yield (f"  run case{key}at{acquired}{name}Test = {take}{end}.expect(safe)"
                       f".then(drained).expect(safe){drop}.then(finish).then(finish)"
                       f".expect(safe and phase == 5 and committed == {published} and freed == {acquired} and closes == {closes})")


def separate_initial_action(source):
    # Quint QNT409 forbids a shared action in Init and Next when translating
    # to TLA+. Clone the body verbatim and redirect only the Init call.
    start = "  action publish("
    init = "  action init = publish("
    if source.count(start) != 1 or source.count(init) != 1:
        raise ValueError("review initial action before adapting for TLC")
    a, b = source.index(start), source.index(init)
    body = source[a:b]
    if not body or body.count("action ") != 1:
        raise ValueError("unexpected publish action boundary")
    return source[:b] + body.replace(start, "  action publishInitial(") + source[b:].replace(init, "  action init = publishInitial(")


def main():
    raven = Path.cwd() / "bin/raven"
    home = subprocess.check_output([raven, "home"], text=True).strip()
    if not home:
        raise ValueError("missing Raven home")
    out = Path(tempfile.mkdtemp(prefix="backdrop-model.", dir=home))
    print(out, flush=True)
    model = Path("window/backdrop/appearance.qnt")
    source = model.read_text()
    print(hashlib.sha256(source.encode()).hexdigest(), flush=True)
    cases = list(witnesses())
    base = source.rstrip().removesuffix("}")

    def check(stage, text, argv, *, env=None):
        work = out / stage
        work.mkdir()
        (work / "appearance.qnt").write_text(text)
        log = out / (stage + ".log")
        with log.open("w") as stream:
            subprocess.run(argv, cwd=work, env=env, stdout=stream, stderr=subprocess.STDOUT, check=True)
        return log.read_text()

    # Quint sends the model to each test evaluator. Bound the input size
    # per test so exhaustive prefix checks do not recompile every other run.
    names = []
    for i in range(0, len(cases), 10):
        body = base + "\n" + "\n".join(cases[i:i+10]) + "\n}\n"
        runs = check(f"directed-{i:03}", body, ["quint", "test", "appearance.qnt", "--backend", "rust",
                                               "--match", "^case", "--max-samples", "1", "--seed", "12345"])
        names.extend(re.findall(r"\bok (case\w+Test) passed 1 test", runs))
        print(f"{len(names)}/{len(cases)} cases", flush=True)
    if sorted(names) != sorted(line.split()[1] for line in cases):
        raise ValueError("missing or duplicate configuration witness")
    print(f"{len(names)} directed cases passed", flush=True)
    # The graph runs outside the checkout, where mise's Quint shim cannot read the pin.
    quint = subprocess.check_output(["mise", "which", "quint"], text=True).strip()
    result = check("graph", separate_initial_action(source),
                   ["mise", "exec", "java@temurin-21.0.13.1+2.0.LTS", "--",
                    raven, "quint", "verify", "appearance.qnt", "--backend", "tlc", "--invariant", "safe"],
                   env=dict(os.environ, RAVEN_TOOL_QUINT=quint))
    graph = re.search(r"([1-9]\d*) distinct states found, 0 states left on queue\.", result)
    if not graph or "[ok] No violation found" not in result or model.read_text() != source:
        raise ValueError("incomplete exploration or changed model")
    print(graph.group())


if __name__ == "__main__":
    main()
