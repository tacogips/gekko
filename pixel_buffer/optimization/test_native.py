"""Negative unit tests for native consumer, Odin test, Metal validation, and otool auditors."""
from pathlib import Path
import sys
import unittest

OPT_DIR = Path(__file__).resolve().parent
if str(OPT_DIR) not in sys.path:
    sys.path.insert(0, str(OPT_DIR))

from check_native import (
    CONSUMER_CASES,
    audit_consumer_output,
    audit_otool_output,
    audit_probe_output,
)


class NativeAuditTest(unittest.TestCase):
    def test_import_only_probe_has_no_command_or_cache_activity(self):
        good = ("VALIDATION device_class=MTLDebugDevice command_class=none\n"
                "PROBE ok=true cache_made=0\n")
        audit_probe_output(good)
        for bad in (good + good, good.replace("=none", "=MTLDebugCommandBuffer"),
                    good.replace("=0", "=01"), good.replace("true", "false"),
                    good.replace("MTLDebugDevice", "notMTLDebugDevice"),
                    good + "PROBE ok=false cache_made=1\n",
                    good + "MTLDebugTexture validation error: bad input\n"):
            with self.assertRaises(ValueError):
                audit_probe_output(bad)

    def _clean_consumer(self):
        lines = [
            "VALIDATION device_class=MTLDebugDevice command_class=MTLDebugCommandBuffer",
            *(f"CASE {name} PASS ok=true" for name in CONSUMER_CASES),
            "MEM stage=high_water device_allocated=67846144 valid=true",
            "MEM stage=after_oversize_and_idle_cap device_allocated=737280 valid=true",
            "MEM stage=before device_allocated=737280 valid=true",
            "MEM stage=after_destroy device_allocated=737280 valid=true",
            f"CONSUMER cases={len(CONSUMER_CASES)} passed={len(CONSUMER_CASES)} failed=0 leaks=0 bad_frees=0",
        ]
        return "\n".join(lines) + "\n"

    def test_clean_consumer_passes(self):
        audit_consumer_output(self._clean_consumer(), "debug")

    def test_consumer_rejects_validation_leaks_mismatch_and_memory_hoarding(self):
        base = self._clean_consumer()
        for bad in (
            base.replace("MTLDebugDevice", "AGXG16GDevice"),
            base + "MTLDebugTexture validation error: invalid layout\n",
            base.replace("CASE reused_changed_pixels PASS", "CASE reused_changed_pixels FAIL"),
            base.replace("leaks=0", "leaks=1"),
            base.replace("bad_frees=0", "bad_frees=1"),
            base.replace("CASE reinit_same_address PASS ok=true\n", ""),
            base + "MISMATCH case=x (0,0)\n",
            base.replace("after_oversize_and_idle_cap device_allocated=737280",
                         "after_oversize_and_idle_cap device_allocated=70000000"),
        ):
            with self.assertRaises(ValueError):
                audit_consumer_output(bad, "debug")

    def test_otool_allowlist_and_headless_purity(self):
        headless_ok = (
            "vectors-speed:\n"
            "\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n"
        )
        self.assertEqual(audit_otool_output(headless_ok, "vectors", "speed", headless=True),
                         ["/usr/lib/libSystem.B.dylib"])

        headless_bad = headless_ok + "\t/System/Library/Frameworks/Metal.framework/Versions/A/Metal (1.0)\n"
        with self.assertRaises(ValueError):
            audit_otool_output(headless_bad, "vectors", "speed", headless=True)

        native_ok = (
            "consumer-speed:\n"
            "\t/System/Library/Frameworks/Metal.framework/Versions/A/Metal (1.0)\n"
            "\t/System/Library/Frameworks/CoreVideo.framework/Versions/A/CoreVideo (1.0)\n"
            "\t/System/Library/Frameworks/IOSurface.framework/Versions/A/IOSurface (1.0)\n"
            "\t/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation (1.0)\n"
            "\t/usr/lib/libSystem.B.dylib (1.0)\n"
        )
        audit_otool_output(native_ok, "consumer", "speed", headless=False)

        # Forbidden framework (AppKit / AVFoundation / MetalKit) must fail
        for bad_fw in (
            "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit (1.0)",
            "/System/Library/Frameworks/AVFoundation.framework/Versions/A/AVFoundation (1.0)",
            "/System/Library/Frameworks/MetalKit.framework/Versions/A/MetalKit (1.0)",
        ):
            with self.assertRaises(ValueError):
                audit_otool_output(native_ok + "\t" + bad_fw + "\n", "consumer", "speed", headless=False)


if __name__ == "__main__":
    unittest.main()
