"""Run from the repository root. Mock all workers, including the check command."""
import json
from pathlib import Path
import subprocess
import tempfile

from pathlib import Path as _RavenPath
import sys as _raven_sys

_RAVEN_PROJECT = _RavenPath(__file__).resolve().parents[3]
_raven_sys.path.insert(0, str(_RAVEN_PROJECT / "scripts"))
import raven_output

name = Path(__file__).resolve().parent.name
cli = ["riela", "workflow"]
args = [name, "--workflow-definition-dir", ".riela/workflows", "--output", "json"]
def run(action, *extra):
    return subprocess.run([*cli, action, *args, *extra], capture_output=True, text=True)

assert json.loads(run("validate").stdout)["valid"]
steps = ["design", "design-review", "implement", "test", "verify", "review", "accepted"]
all_steps = [*steps, "design-revision"]
revision = json.loads((Path(__file__).with_name("nodes") / "node-design-revision.json").read_text())
assert (revision["executionBackend"], revision["model"], revision["effort"]) == ("antigravity-agent", "gemini-4-neon", "medium")
inspection = json.loads(run("inspect").stdout)
assert set(inspection["stepIds"]) == set(all_steps)
yes = {"when":{"approved":True}, "payload":{"passed":True,"accepted":True}}
no = {"when":{"approved":False}, "payload":{"passed":False}}
good = dict.fromkeys(all_steps,yes)
retry = dict(good, **{s:[no,yes,yes] for s in ("design-review","verify","review")})
expected = steps[:2] + ["design-revision"] + steps[1:5] + steps[3:6] + steps[3:]
nodes = Path(__file__).resolve().parent / "nodes"
implementation = json.loads((nodes / "node-implement.json").read_text())
assert (implementation["executionBackend"], implementation["model"], implementation["effort"]) == (
    "codex-agent", "gpt-6.1-terra", "high")
for step in ("test", "review", "design-review"):
    node = json.loads((nodes / f"node-{step}.json").read_text())
    assert (node["executionBackend"], node["model"]) == ("antigravity-agent", "gemini-4-neon")
with tempfile.TemporaryDirectory(dir=raven_output.home()) as tmp:
    path = Path(tmp)/"scenario.json"
    for scenario, order in [(good,steps), (retry,expected), (dict(good,review=[no]*20),None)]:
        path.write_text(json.dumps(scenario))
        p = run("run", "--mock-scenario", str(path))
        result = json.loads(p.stdout)
        if order is None:
            assert result["status"] == "failed" and p.returncode != 0
            assert result["failureKind"] == "maxStepsExceeded"
            diag = result["stepBudgetDiagnostic"]
            counts = diag["perStepExecutionCounts"]
            assert counts.get("accepted", 0) == 0 and counts["review"] > 1
            assert diag["executionCount"] == inspection["defaultMaxSteps"]
            print(name, "blocked after repeated rejection", counts, flush=True)
        else:
            history = [e["stepId"] for e in result["session"]["executions"]]
            print(name, result["status"], history, flush=True)
            assert p.returncode == 0 and result["status"] == "completed" and history == order
            assert result["rootOutput"]["accepted"] is True
