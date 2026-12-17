"""Independent controls for the lifetime vector parser's coverage gate."""
import importlib.util
import json
from subprocess import CompletedProcess
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('lifetime_verify', Path(__file__).with_name('verify.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class VectorAuditTest(unittest.TestCase):
    def test_clip_controls_require_exact_diagnostic_and_exit(self):
        baseline = b"scoped parent-window source-origin visible-retry balanced\n"
        module.audit_clip_result(CompletedProcess([], 0, baseline, b""))
        for name, (_, _, _, message) in module.CLIP_CASES.items():
            module.audit_clip_result(CompletedProcess([], 1, b"", message), message)
            for code, out, err in ((0, b"", message), (1, baseline, message), (-9, b"", message),
                                   (124, b"", b""), (1, b"", message + b"error"),
                                   (1, b"", message[:-2] + bytes([message[-2] ^ 1]) + b"\n"), (2, b"", b"")):
                with self.subTest(case=name, code=code), self.assertRaises(ValueError):
                    module.audit_clip_result(CompletedProcess([], code, out, err), message)
            with self.assertRaises(ValueError):
                module.audit_clip_result(CompletedProcess([], 1, b"", message))

    def test_lean_end_control_requires_two_designated_failures(self):
        source = module.MODEL.read_bytes()
        lines = source.decode().splitlines()
        errors = []
        for name, goals in (("no_double_end", 1), ("balanced", 2)):
            pos = next(i for i, line in enumerate(lines, 1) if line.startswith("theorem " + name + " ")) + 2
            errors.append(dict(fileName=module.MODEL.name, severity="error", isSilent=False,
                               pos=dict(line=pos), endPos=dict(line=pos), kind="Tactic.unsolvedGoals",
                               data="unsolved goals" + "\n⊢ False" * goals))
        def check(status, records, stderr=b"", mutant=True):
            data = "".join(json.dumps(item) + "\n" for item in records).encode()
            module.audit_lean_end(CompletedProcess([], status, data, stderr), source, mutant)

        check(0, [], mutant=False)
        check(1, errors)
        for args in ((1, errors, b"", False), (0, errors, b"", False), (0, []),
                     (-9, errors), (124, errors), (1, errors, b"unexpected"),
                     (1, errors[:1]), (1, errors + errors), (1, errors[::-1])):
            with self.subTest(args=args), self.assertRaises(ValueError):
                check(*args)
        for field, value in (("fileName", "Other.lean"), ("severity", "warning"),
                             ("kind", "syntax"), ("pos", {"line": 1}), ("isSilent", True),
                             ("endPos", {"line": len(lines)}), ("data", "unsolved goals\n⊢ True")):
            with self.subTest(field=field), self.assertRaises(ValueError):
                check(1, [dict(errors[0], **{field: value}), errors[1]])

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
