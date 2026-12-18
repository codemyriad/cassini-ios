#!/usr/bin/env python3
"""Offline regressions for Cohere/pins.json and scripts/bundle-cohere.py patch pinning."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("bundle_cohere", ROOT / "scripts/bundle-cohere.py")
bundle_cohere = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(bundle_cohere)


class BundleCohereTests(unittest.TestCase):
    def test_framework_exports_every_symbol_loaded_by_the_bridge(self) -> None:
        import re

        source = (ROOT / "Sources/CCohereBridge/bridge.c").read_text()
        symbols = re.findall(r"LOAD_SYM\(\w+, (transcribe_\w+)\);", source)
        self.assertIn("transcribe_model_backend", symbols)
        self.assertEqual(set(symbols), set(bundle_cohere.EXPORTS))

    def test_native_style_and_word_timing_flags(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            probe = Path(temporary) / "cohere-style"
            subprocess.run(["cc", "-I", ROOT / "Sources/CCohereBridge/include", ROOT / "scripts/test-cohere-style.c",
                            "-ldl", "-pthread", "-o", probe], check=True)
            subprocess.run([probe], check=True)

    def test_pinned_auto_cjk_patch_verifies(self) -> None:
        patches = bundle_cohere.verified_patches()
        names = [pin["name"] for _, pin in patches]
        self.assertIn("transcribe-auto-cjk.patch", names)
        for path, pin in patches:
            self.assertTrue(path.is_file())
            self.assertEqual(path.stat().st_size, pin["bytes"])
            self.assertEqual(bundle_cohere.digest(path), pin["sha256"])

    def test_source_stamp_changes_when_patch_pin_changes(self) -> None:
        original = bundle_cohere.source_stamp()
        saved = list(bundle_cohere.PATCHES)
        try:
            bundle_cohere.PATCHES = []
            unpatched = bundle_cohere.source_stamp()
            self.assertNotEqual(original, unpatched)
        finally:
            bundle_cohere.PATCHES = saved

    def test_verify_rejects_mismatched_patch_digest(self) -> None:
        patch_path = ROOT / "Cohere/transcribe-auto-cjk.patch"
        bad_pin = {
            "name": "transcribe-auto-cjk.patch",
            "bytes": patch_path.stat().st_size,
            "sha256": "0" * 64,
        }
        with self.assertRaises(ValueError):
            bundle_cohere.verify(patch_path, bad_pin)


if __name__ == "__main__":
    unittest.main()
