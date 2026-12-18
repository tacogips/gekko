import json
from pathlib import Path
import tempfile
import unittest
import verify_scoped_dual as scoped

class ScopedDualAuditTests(unittest.TestCase):
    def test_coverage_requires_both_pools_and_visibility(self):
        requests = [{'kind': kind, 'pool': {'#bigint': str(pool)}, 'visible': visible}
                    for kind, pool, visible in (('pool', 0, False), ('pool', 1, False),
                                                ('draw', 0, True), ('draw', 1, False))]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'trace.json'
            def write(items):
                path.write_text(json.dumps({'states': [{'request': item} for item in items]}))
            write(requests)
            scoped.audit_random_coverage([path])
            for index in range(len(requests)):
                write(requests[:index] + requests[index + 1:])
                with self.assertRaisesRegex(ValueError, 'missing scoped random coverage'):
                    scoped.audit_random_coverage([path])

    def test_replay_rejects_incomplete_and_dirty_results(self):
        good = 'Replayed 2 traces (scoped-two-pool) leaks=0 bad_frees=0\nCOVERAGE traces=2 steps=3\n'
        scoped.audit_replay(good, 2, 3)
        for bad in (good.replace('steps=3', 'steps=2'), good.replace('leaks=0', 'leaks=1'),
                    good.replace('bad_frees=0', 'bad_frees=1'), good + 'extra\n'):
            with self.assertRaises(ValueError):
                scoped.audit_replay(bad, 2, 3)

    def test_directed_inventory_matches_model(self):
        source = scoped.SPEC.read_text()
        self.assertEqual(scoped.NAMES, ('sharedScopeTest', 'foreignScopeTest', 'encodingPeerTest',
                                        'pressureEpochTest', 'discardScopeTest', 'scopedRollbackTest',
                                        'commandReuseTest', 'submittedDrawTest', 'immediateTerminalTest'))
        self.assertTrue(all('run ' + name + ' =' in source for name in scoped.NAMES))

    def test_unabandoned_cancel_control(self):
        states = [{'request': {'kind': 'scope'}} for _ in range(18)]
        states[12] = {'request': {'kind': 'command'}, 'command': {'#bigint': '4'}}
        states[14] = {'request': {'kind': 'pool', 'input': {'op': 'cancel'}}}
        trace = {'states': states}
        invalid = scoped.invalid_unabandoned_cancel(trace)
        self.assertEqual(invalid['states'], states[:12] + [states[14]])
        self.assertEqual(len(trace['states']), 18)
        scoped.audit_cancel_rejection('trace step 12 action pool kind ACTION_REJECTED\n  op = "Cancel"\n')
        for output in ('trace step 12 action pool kind STATE_MISMATCH\n  op = "Cancel"\n',
                       'trace step 11 action pool kind ACTION_REJECTED\n  op = "Cancel"\n',
                       'trace step 12 action pool kind ACTION_REJECTED\n  op = "Cancel"\n  field command: bad\n'):
            with self.assertRaises(ValueError):
                scoped.audit_cancel_rejection(output)
        states[12]['command']['#bigint'] = '0'
        with self.assertRaises(ValueError):
            scoped.invalid_unabandoned_cancel(trace)
