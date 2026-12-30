"""Exercise the fail-closed rules for a post-reap process group sweep."""

import errno
import signal
import unittest
from unittest import mock

import owned_group


class SweepTests(unittest.TestCase):
    def setUp(self):
        self.denial = PermissionError(errno.EPERM, "group denied")

    def sweep(self, *, error=None, members=(), read_error=None, platform="darwin"):
        with (mock.patch.object(owned_group.sys, "platform", platform),
              mock.patch.object(owned_group.os, "killpg", side_effect=error) as kill,
              mock.patch.object(owned_group, "read_members", return_value=members,
                                side_effect=read_error) as read):
            try:
                owned_group.sweep_group(42)
            finally:
                kill.assert_called_once_with(42, signal.SIGKILL)
                if platform == "darwin" and error is self.denial:
                    read.assert_called_once_with(42)
                else:
                    read.assert_not_called()

    def test_missing_group_is_accepted(self):
        self.sweep(error=ProcessLookupError(errno.ESRCH, "gone"))

    def test_only_zombies_or_no_members_are_accepted(self):
        self.sweep(error=self.denial)
        self.sweep(error=self.denial, members=[(42, 5), (43, 5)])
        with self.assertRaises(PermissionError) as caught:
            self.sweep(error=self.denial, members=[(42, 5), (43, 2)])
        self.assertIs(caught.exception, self.denial)

    def test_inspection_error_is_chained(self):
        inspection = OSError("sysctl failed")
        with self.assertRaises(PermissionError) as caught:
            self.sweep(error=self.denial, read_error=inspection)
        self.assertIs(caught.exception, self.denial)
        self.assertIs(caught.exception.__cause__, inspection)

    def test_other_platform_does_not_inspect(self):
        with self.assertRaises(PermissionError) as caught:
            self.sweep(error=self.denial, platform="linux")
        self.assertIs(caught.exception, self.denial)

    def test_eacces_does_not_inspect(self):
        denial = PermissionError(errno.EACCES, "access denied")
        with self.assertRaises(PermissionError) as caught:
            self.sweep(error=denial)
        self.assertIs(caught.exception, denial)

    def test_unknown_machine_is_refused(self):
        with mock.patch.object(owned_group.platform, "machine", return_value="unknown"):
            with self.assertRaisesRegex(OSError, "unsupported kinfo_proc layout"):
                owned_group.read_members(42)

    def test_malformed_record_length_is_refused(self):
        def sysctl(mib, length, data, size, new, new_length):
            size._obj.value = 1
            return 0

        with (mock.patch.object(owned_group.platform, "machine", return_value="arm64"),
              mock.patch.object(owned_group.ctypes, "CDLL") as library):
            library.return_value.sysctl.side_effect = sysctl
            with self.assertRaisesRegex(OSError, "invalid KERN_PROC_PGRP byte count"):
                owned_group.read_members(42)


if __name__ == "__main__":
    unittest.main()
