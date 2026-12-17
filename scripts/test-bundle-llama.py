#!/usr/bin/env python3
"""Offline regressions for Llama/pins.json and scripts/bundle-llama.py."""
import importlib.util
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("bundle_llama", ROOT / "scripts/bundle-llama.py")
bundle_llama = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(bundle_llama)


class BundleLlamaTests(unittest.TestCase):
    def test_pins_and_shim_exist(self) -> None:
        self.assertEqual(bundle_llama.PINS["engine"], "llama.cpp")
        self.assertEqual(bundle_llama.DEPLOYMENT_TARGET, "18.0")
        self.assertTrue(bundle_llama.SHIM_SOURCE.is_file())
        self.assertEqual(len(bundle_llama.PINS["archive"]["sha256"]), 64)
        self.assertGreater(bundle_llama.PINS["archive"]["bytes"], 1_000_000)

    def test_exports_cover_all_runtime_symbols(self) -> None:
        expected = {
            "zirmeto_llama_rt_open",
            "zirmeto_llama_rt_count_tokens",
            "zirmeto_llama_rt_complete",
            "zirmeto_llama_rt_cancel",
            "zirmeto_llama_rt_result_free",
            "zirmeto_llama_rt_close",
        }
        self.assertEqual(set(bundle_llama.EXPORTS), expected)

    def test_check_build_version_accepts_ios_18_and_rejects_higher(self) -> None:
        bundle_llama.check_build_version("ios-arm64", "platform IOS\nminos 18.0\nsdk 27.0\n")
        bundle_llama.check_build_version("ios-sim-arm64", "platform IOSSIMULATOR\nminos 18.0\nsdk 27.0\n")
        with self.assertRaises(ValueError):
            bundle_llama.check_build_version("ios-arm64", "platform IOS\nminos 26.0\nsdk 27.0\n")

    def test_verify_rejects_mismatched_digest(self) -> None:
        bad_pin = {
            "name": bundle_llama.SHIM_SOURCE.name,
            "bytes": bundle_llama.SHIM_SOURCE.stat().st_size,
            "sha256": "0" * 64,
        }
        with self.assertRaises(ValueError):
            bundle_llama.verify(bundle_llama.SHIM_SOURCE, bad_pin)


if __name__ == "__main__":
    unittest.main()
