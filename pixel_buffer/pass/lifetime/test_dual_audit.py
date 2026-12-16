"""Check that clean process exits cannot hide a different production replay."""
import unittest

from verify_dual import audit, audit_links

REPORT = """Replayed 1 traces (two-pool) leaks=0 bad_frees=0
COVERAGE traces=1 steps=2 reordered=0 scenario0=1 scenario1=0 scenario2=0
EDGES empty_traces=0
HIST init 0 1
HIST draw 1 1
"""


class DualAudit(unittest.TestCase):
    def test_histogram_requires_exact_operation_and_result_counts(self):
        expected = {("init",0): 1, ("draw",1): 1}
        audit(REPORT, 1, 2, expected)
        for invalid in ("", REPORT.replace("draw 1", "draw 0"),
                        REPORT.replace("draw", "init"), REPORT.replace("draw 1", "init 0"),
                        REPORT.replace("HIST init 0 1", "HIST init 0 2"),
                        REPORT.replace("empty_traces=0", "empty_traces=1"),
                        REPORT.replace("bad_frees=0", "bad_frees=1")):
            with self.subTest(text=invalid), self.assertRaises(ValueError):
                audit(invalid, 1, 2, expected)

    def test_link_audit_is_headless(self):
        system = "/usr/lib/libSystem.B.dylib"
        output = "executable:\n\t" + system + " (compatibility version 1.0.0)\n"
        audit_links(output)
        for invalid in ("", output + system, output + "/System/Library/Frameworks/Metal.framework/Metal"):
            with self.assertRaises(ValueError):
                audit_links(invalid)


if __name__ == '__main__':
    unittest.main()
