"""Independent controls for the lifetime vector parser's coverage gate."""
import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('lifetime_verify', Path(__file__).with_name('verify.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class VectorAuditTest(unittest.TestCase):
    def test_rejects_bad_and_incomplete_records(self):
        valid = b'take 0 0 0 0 0 0 0 0 0 0\n'
        cases = (b'', valid, valid + valid,
                 valid.replace(b'take', b'unknown'),
                 valid.replace(b'take 0', b'take 6'),
                 valid.replace(b' 0\n', b' 2\n'),
                 valid.rstrip(b'\n'), valid.replace(b' 0 ', b'  0 ', 1))
        for data in cases:
            with self.subTest(data=data), self.assertRaises(ValueError):
                module.table(data)

    def test_complete_grid_and_missing_or_duplicate_key(self):
        rows = [f'{tag} {phase} {prior} {arg} 0 0 0 0 0 0 0\n'.encode()
                for tag, args in module.FAMILIES.items()
                for phase in range(6) for prior in range(23) for arg in args]
        self.assertEqual(len(module.table(b''.join(rows))), 48300)
        for data in (b''.join(rows[:-1]), b''.join(rows + rows[:1])):
            with self.assertRaises(ValueError):
                module.table(data)

    def test_complete_grid_rejects_corrupt_output_fields(self):
        rows = [f'{tag} {phase} {prior} {arg} 0 0 0 0 0 0 0\n'.encode()
                for tag, args in module.FAMILIES.items()
                for phase in range(6) for prior in range(23) for arg in args]
        fields = rows[0].decode('ascii').split()
        # Check output phase, error, encoder obligation and event independently
        # while leaving the complete set of input keys intact.
        for index, invalid in ((4, '6'), (7, '23'), (8, '2'), (10, '2')):
            corrupted = fields.copy()
            corrupted[index] = invalid
            data = (' '.join(corrupted) + '\n').encode() + b''.join(rows[1:])
            with self.subTest(index=index), self.assertRaises(ValueError):
                module.table(data)


if __name__ == '__main__':
    unittest.main()
