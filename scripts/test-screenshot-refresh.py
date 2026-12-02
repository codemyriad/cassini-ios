#!/usr/bin/env python3
"""Offline deterministic checks for the vendored nightly screenshot-refresh wiring (D-1239)."""

from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import pathlib
import stat
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
VENDOR_DIR = ROOT / ".github/screenshot-refresh"
WORKFLOW = ROOT / ".github/workflows/screenshot-refresh.yml"
SETUP_ACTION = ROOT / ".github/actions/screenshot-refresh-setup/action.yml"
REFRESH_SCRIPT = ROOT / "scripts/screenshot-refresh.sh"


def load_refresh_gate():
    spec = importlib.util.spec_from_file_location("refresh_gate", VENDOR_DIR / "refresh_gate.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def sha256_file(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def parse_sha256sums(path: pathlib.Path) -> dict[str, str]:
    entries: dict[str, str] = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line:
            continue
        digest, name = line.split(None, 1)
        entries[name.lstrip("*")] = digest
    return entries


class ScreenshotRefreshWiringTests(unittest.TestCase):
    def test_vendored_files_match_sha256sums(self):
        sums_path = VENDOR_DIR / "SHA256SUMS"
        self.assertTrue(sums_path.is_file(), f"missing {sums_path}")
        expected = parse_sha256sums(sums_path)
        self.assertEqual(
            set(expected),
            {"apps.json", "refresh_gate.py", "screenshot-refresh.yml"},
        )
        locations = {
            "apps.json": VENDOR_DIR / "apps.json",
            "refresh_gate.py": VENDOR_DIR / "refresh_gate.py",
            "screenshot-refresh.yml": WORKFLOW,
        }
        for name, target in locations.items():
            with self.subTest(file=name):
                self.assertTrue(target.is_file(), f"missing vendored file {target}")
                self.assertEqual(sha256_file(target), expected[name])

    def test_apps_json_and_command_script_wiring(self):
        gate = load_refresh_gate()
        config = gate.load_config(str(VENDOR_DIR / "apps.json"))
        app_id, app = gate.app_for(config, "codemyriad/cassini-ios")
        self.assertEqual(app_id, "ios")
        self.assertEqual(app["shots"], ["docs/screenshots"])
        self.assertEqual(app["command"], "scripts/screenshot-refresh.sh")
        self.assertEqual(app["runs_on"], ["self-hosted", "macOS", "ARM64", "cm-mac-m4"])

        command_path = ROOT / app["command"]
        self.assertTrue(command_path.is_file(), f"missing {command_path}")
        mode = command_path.stat().st_mode
        self.assertTrue(mode & stat.S_IXUSR, f"{command_path} must be executable")
        self.assertTrue(os.access(command_path, os.X_OK), f"{command_path} must be executable")

    def test_setup_action_pins_xcode_and_toolchain(self):
        self.assertTrue(SETUP_ACTION.is_file(), f"missing {SETUP_ACTION}")
        text = SETUP_ACTION.read_text(encoding="utf-8")
        self.assertIn("using: composite", text)
        self.assertIn("/Applications/Xcode_27.0.app/Contents/Developer", text)
        self.assertIn("DEVELOPER_DIR=", text)
        self.assertIn("CASSINI_LOCK_MINUTES=", text)
        self.assertIn("CASSINI_KEEP_SIMS=", text)
        self.assertIn("command -v xcodegen", text)
        self.assertIn("xcodebuild -version", text)
        self.assertIn("xcrun simctl list runtimes", text)

    def _run_refresh_wrapper(self, *, screenshots_rc: int = 0, extra_env: dict[str, str] | None = None,
                             args: list[str] | None = None) -> tuple[subprocess.CompletedProcess[str], dict]:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            record = tmp_path / "record.json"
            clean_log = tmp_path / "clean.log"
            fake_shots = tmp_path / "fake-screenshots.sh"
            fake_test = tmp_path / "fake-test.sh"

            fake_shots.write_text(
                "#!/bin/bash\n"
                "set -euo pipefail\n"
                f"record={str(record)!r}\n"
                "/usr/bin/python3 - \"$record\" \"$@\" <<'PY'\n"
                "import json, os, sys\n"
                "with open(sys.argv[1], 'w', encoding='utf-8') as f:\n"
                "    json.dump({\n"
                "        'args': sys.argv[2:],\n"
                "        'prefix': os.environ.get('CASSINI_SIM_PREFIX', ''),\n"
                "        'lock': os.environ.get('CASSINI_LOCK_MINUTES', ''),\n"
                "        'keep': os.environ.get('CASSINI_KEEP_SIMS', ''),\n"
                "    }, f)\n"
                "PY\n"
                f"exit {screenshots_rc}\n",
                encoding="utf-8",
            )
            fake_test.write_text(
                "#!/bin/bash\n"
                "set -euo pipefail\n"
                f"printf '%s|%s\\n' \"$*\" \"${{CASSINI_SIM_PREFIX:-}}\" >> {str(clean_log)!r}\n",
                encoding="utf-8",
            )
            fake_shots.chmod(0o755)
            fake_test.chmod(0o755)

            env = {
                "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                "HOME": os.environ.get("HOME", tmp),
                "CASSINI_SCREENSHOTS_SCRIPT": str(fake_shots),
                "CASSINI_TEST_SCRIPT": str(fake_test),
            }
            if extra_env:
                env.update(extra_env)

            result = subprocess.run(
                [str(REFRESH_SCRIPT), *(args or [])],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            data = json.loads(record.read_text(encoding="utf-8")) if record.exists() else {}
            data["clean_lines"] = (
                clean_log.read_text(encoding="utf-8").splitlines() if clean_log.exists() else []
            )
            return result, data

    def test_wrapper_runner_prefix_defaults_and_cleanup_on_success(self):
        result, data = self._run_refresh_wrapper(
            extra_env={"RUNNER_NAME": "scw32-ios 1/extra"},
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(data["args"], [])
        self.assertEqual(data["prefix"], "ts-ci-shot-refresh-scw32-ios-1-extra")
        self.assertEqual(data["lock"], "90")
        self.assertEqual(data["keep"], "0")
        self.assertEqual(data["clean_lines"], ["clean|ts-ci-shot-refresh-scw32-ios-1-extra"])

    def test_wrapper_propagates_failure_and_still_cleans(self):
        result, data = self._run_refresh_wrapper(
            screenshots_rc=7,
            extra_env={"RUNNER_NAME": "scw32-ios-2"},
        )
        self.assertEqual(result.returncode, 7)
        self.assertEqual(data["clean_lines"], ["clean|ts-ci-shot-refresh-scw32-ios-2"])

    def test_wrapper_respects_keep_sims_and_custom_prefix(self):
        result, data = self._run_refresh_wrapper(
            extra_env={
                "CASSINI_SIM_PREFIX": "ts-custom-prefix",
                "CASSINI_KEEP_SIMS": "1",
                "CASSINI_LOCK_MINUTES": "45",
            },
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(data["prefix"], "ts-custom-prefix")
        self.assertEqual(data["keep"], "1")
        self.assertEqual(data["lock"], "45")
        self.assertEqual(data["clean_lines"], [])

    def test_wrapper_local_prefix_without_runner_name(self):
        result, data = self._run_refresh_wrapper()
        self.assertEqual(result.returncode, 0, result.stderr)
        expected_prefix = f"ts-{ROOT.name}"
        self.assertEqual(data["prefix"], expected_prefix)
        self.assertEqual(data["clean_lines"], [f"clean|{expected_prefix}"])

    def test_refresh_gate_check_and_collect_on_temp_repo(self):
        gate = load_refresh_gate()
        config = gate.load_config(str(VENDOR_DIR / "apps.json"))
        _, app = gate.app_for(config, "codemyriad/cassini-ios")

        with tempfile.TemporaryDirectory() as tmp:
            repo = pathlib.Path(tmp) / "repo"
            out = pathlib.Path(tmp) / "artifact"
            repo.mkdir()

            def git(*args: str) -> None:
                subprocess.run(
                    ["git", "-C", str(repo), *args],
                    check=True,
                    capture_output=True,
                    text=True,
                    env={
                        **os.environ,
                        "GIT_AUTHOR_NAME": "Test",
                        "GIT_AUTHOR_EMAIL": "test@example.com",
                        "GIT_COMMITTER_NAME": "Test",
                        "GIT_COMMITTER_EMAIL": "test@example.com",
                    },
                )

            git("init", "-b", "main")
            (repo / "docs/screenshots/light").mkdir(parents=True)
            (repo / "docs/screenshots/light/01-library.png").write_bytes(b"old-png")
            (repo / "docs/screenshots/light/obsolete.png").write_bytes(b"stale-png")
            (repo / "scripts").mkdir(parents=True)
            (repo / "scripts/screenshot-refresh.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
            (repo / "Cassini").mkdir(parents=True)
            (repo / "Cassini/App.swift").write_text("// initial\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "initial screenshots")

            clean_state = gate.check(str(repo), app)
            self.assertFalse(clean_state["stale"])
            self.assertFalse(clean_state["run"])

            # Land a UI-facing commit after the screenshots.
            (repo / "Cassini/App.swift").write_text("// ui tweak\n", encoding="utf-8")
            git("add", "Cassini/App.swift")
            git("commit", "-m", "ui tweak")

            stale_state = gate.check(str(repo), app)
            self.assertTrue(stale_state["stale"])
            self.assertTrue(stale_state["command_present"])
            self.assertTrue(stale_state["run"])

            # Simulate screenshot refresh modifying one PNG, adding one, and removing an obsolete one.
            (repo / "docs/screenshots/light/01-library.png").write_bytes(b"new-png")
            (repo / "docs/screenshots/light/02-new.png").write_bytes(b"added-png")
            (repo / "docs/screenshots/light/obsolete.png").unlink()

            manifest = gate.collect(str(repo), app, str(out))
            self.assertEqual(
                manifest["changed"],
                ["docs/screenshots/light/01-library.png", "docs/screenshots/light/02-new.png"],
            )
            self.assertEqual(
                manifest["deleted"],
                ["docs/screenshots/light/obsolete.png"],
            )

    def test_refresh_gate_uses_screenshot_source_trailer_after_squash_merge(self):
        gate = load_refresh_gate()
        config = gate.load_config(str(VENDOR_DIR / "apps.json"))
        _, app = gate.app_for(config, "codemyriad/cassini-ios")

        with tempfile.TemporaryDirectory() as tmp:
            repo = pathlib.Path(tmp) / "repo"
            repo.mkdir()

            def git(*args: str) -> str:
                return subprocess.run(
                    ["git", "-C", str(repo), *args],
                    check=True,
                    capture_output=True,
                    text=True,
                    env={
                        **os.environ,
                        "GIT_AUTHOR_NAME": "Test",
                        "GIT_AUTHOR_EMAIL": "test@example.com",
                        "GIT_COMMITTER_NAME": "Test",
                        "GIT_COMMITTER_EMAIL": "test@example.com",
                    },
                ).stdout.strip()

            git("init", "-b", "main")
            (repo / "docs/screenshots/light").mkdir(parents=True)
            (repo / "docs/screenshots/light/01-library.png").write_bytes(b"v1-png")
            (repo / "scripts").mkdir(parents=True)
            (repo / "scripts/screenshot-refresh.sh").write_text("#!/bin/bash\nexit 0\n", encoding="utf-8")
            (repo / "Cassini").mkdir(parents=True)
            (repo / "Cassini/App.swift").write_text("// v1\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-m", "initial screenshots")
            rendered_sha = git("rev-parse", "HEAD")

            # A UI commit lands on main while the refresh rendered at rendered_sha is in flight.
            (repo / "Cassini/App.swift").write_text("// v2 ui change\n", encoding="utf-8")
            git("add", "Cassini/App.swift")
            git("commit", "-m", "ui change during refresh")
            ui_sha = git("rev-parse", "HEAD")

            # The refresh PR squash-merges on top of the UI commit, carrying Screenshot-Source.
            (repo / "docs/screenshots/light/01-library.png").write_bytes(b"v1-refreshed-png")
            git("add", "docs/screenshots/light/01-library.png")
            git(
                "commit",
                "-m",
                f"Refresh iOS screenshots\n\nScreenshot-Source: {rendered_sha}",
            )

            state = gate.check(str(repo), app)
            self.assertEqual(state["rendered"], rendered_sha)
            self.assertTrue(state["stale"])
            self.assertTrue(state["run"])
            self.assertEqual([c["sha"] for c in state["ui_commits"]], [ui_sha])


if __name__ == "__main__":
    unittest.main()
