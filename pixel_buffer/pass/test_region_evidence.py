"""Regression controls for the nested region verifier."""
import unittest
import region_evidence as region


class RegionEvidenceTests(unittest.TestCase):
    def test_success_marker_is_insufficient(self):
        for stage in (*region.EXITS, *region.MODES, 'deps'):
            with self.subTest(stage=stage), self.assertRaises(ValueError):
                region.audit(stage, 'success\n')

    def test_duplicate_fields(self):
        with self.assertRaises(ValueError):
            region.record('{"exit":1,"exit":0}')

    def test_exit_order_timeout_and_missing_result(self):
        logs = ''.join('{"argv":[],"expected":0}\n exit 0 seconds 1.2\n' for _ in range(9))
        for bad in (logs.replace('exit 0', 'exit 1', 1), logs + 'TIMEOUT\n', logs[:-6]):
            with self.assertRaisesRegex(ValueError, 'command'):
                region.audit('lean', bad)

    def test_replay_requires_both_builds_and_controls(self):
        logs = ''.join('{"argv":[],"expected":%d}\n exit %d seconds 1.2\n' % (code, code)
                       for code in region.EXITS['replay'])
        result = ('Replayed 204 traces (pixel-buffer-region) leaks=0 bad_frees=0\n'
                  'Replayed 1 traces (pixel-buffer-region) leaks=0 bad_frees=0\n'
                  'COVERAGE traces=204 steps=10055\n')
        region.audit('replay', logs + result * 2)
        for bad in (result, result * 2 + result, result + result.replace('10055', '10054')):
            with self.assertRaisesRegex(ValueError, 'incomplete replay'):
                region.audit('replay', logs + bad)
