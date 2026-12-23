"""Recovery must restart a rejected design on the editor its graph routes to."""
import json
from pathlib import Path
import unittest

from riela_continue import restart

WORKFLOWS = Path(__file__).resolve().parents[1] / ".riela" / "workflows"


def budget_events(name, entry, *, resumed):
    session = name + "-session-1"
    diagnostic = "loop budget exceeded: session wall-clock 2ms"
    common = {"sessionId": session, "workflowId": name, "currentStepId": entry}
    step = dict(common, type="step_completed")
    budget = dict(common, type="budget_exceeded", loopBudgetAction="fail",
                  loopBudgetDiagnostic=diagnostic, loopBudgetElapsedMs=2,
                  loopBudgetMaxWallClockMs=1)
    end = dict(common, type="session_completed", status="failed", exitCode=1)
    if resumed:
        error = {"type": "session_failure", "sessionId": session, "exitCode": 1,
                 "error": f'loopBudgetExceeded("{diagnostic}")'}
    else:
        error = {"sessionId": session, "failureKind": "budgetExceeded", "target": name,
                 "persistedSession": True, "status": "failed"}
    return [step, budget, end, error]


class RecoveryEntryTest(unittest.TestCase):
    def assert_entry(self, name, stopped, expected, *, has_proof_gate):
        for resumed in (False, True):
            with self.subTest(name=name, stopped=stopped, resumed=resumed):
                events = budget_events(name, stopped, resumed=resumed)
                self.assertEqual(
                    restart(name, events, has_proof_gate=has_proof_gate),
                    (name + "-session-1", expected))

    def test_rejected_design_resumes_on_its_revision_editor(self):
        revised = 0
        for path in sorted(WORKFLOWS.glob("*/workflow.json")):
            graph = json.loads(path.read_text())
            steps = {step["id"]: step for step in graph["steps"]}
            if "design-revision" not in steps:
                continue
            revised += 1
            name = graph["workflowId"]
            rejections = [
                edge["toStepId"]
                for step in ("prove", "design-review") if step in steps
                for edge in steps[step]["transitions"] if edge["label"].startswith("!")]
            self.assertEqual(set(rejections), {"design-revision"}, name)
            self.assert_entry(name, rejections[-1], "design-revision",
                              has_proof_gate="prove" in steps)
        self.assertGreater(revised, 0)

    def test_initial_design_and_proof_gate_entries_are_unchanged(self):
        self.assert_entry("atlas", "design", "design", has_proof_gate=False)
        self.assert_entry("atlas", "design-review", "design-review", has_proof_gate=False)
        for stopped in ("prove", "design-review"):
            self.assert_entry("copy-stalls", stopped, "prove", has_proof_gate=True)

    def test_unknown_entry_is_not_resumed(self):
        events = budget_events("atlas", "design-approval", resumed=False)
        self.assertIsNone(restart("atlas", events))


if __name__ == "__main__":
    unittest.main()
