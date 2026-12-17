import json
from pathlib import Path
import tempfile
import unittest

import verify_scoped as scoped


class ScopedAuditTests(unittest.TestCase):
    def test_replay_requires_exact_counts_and_clean_memory(self):
        good = 'Replayed 2 traces (scoped-pool) leaks=0 bad_frees=0\nCOVERAGE traces=2 steps=3\n'
        scoped.audit_replay(good, 2, 3)
        for bad in (good.replace('steps=3', 'steps=2'), good.replace('leaks=0', 'leaks=1'),
                    good + 'unexpected\n', ''):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                scoped.audit_replay(bad, 2, 3)

    def test_trace_checks_status_length_and_duplicates(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'trace.json'
            trace = {'#meta': {'status': 'ok'}, 'states': [{'request': 0}, {'request': 1}]}
            path.write_text(json.dumps(trace))
            seen = set()
            scoped.audit_trace(path, 1, seen)
            with self.assertRaises(ValueError):
                scoped.audit_trace(path, 1, seen)
            with self.assertRaises(ValueError):
                scoped.audit_trace(path, 2, set())
            trace['#meta']['status'] = 'error'
            path.write_text(json.dumps(trace))
            with self.assertRaises(ValueError):
                scoped.audit_trace(path, 1, set())


if __name__ == '__main__':
    unittest.main()
