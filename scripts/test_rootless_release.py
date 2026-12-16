import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib
import unittest
from unittest.mock import patch

from rootless_version import package_name, package_revision


spec = importlib.util.spec_from_file_location("sync", Path(__file__).with_name("sync-rootless-releases.py"))
sync = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sync)


def release(version, revision):
    filename = package_name(version, revision)
    return {
        "tag_name": f"v{version}-{revision}-rootless", "draft": False, "prerelease": False,
        "assets": [{"name": name, "state": "uploaded"} for name in (filename, filename + ".sha256")],
    }


class RootlessReleaseTests(unittest.TestCase):
    def test_v8_patch_preserves_upstream_dev_dependencies(self):
        manifest = "codex-rs/code-mode-runtime/Cargo.toml"
        host_patch = Path(__file__).resolve().parents[1] / "patches/rootless/codex-code-mode-host-0.168.0-ios.patch"
        # Codex 0.178.0 inserted futures before pretty_assertions.
        original = """[dependencies]
tokio = { workspace = true, features = ["macros", "rt", "sync", "time"] }
tokio-util = { workspace = true, features = ["codec", "compat", "rt"] }
tracing = { workspace = true }
v8 = { workspace = true, features = ["v8_enable_sandbox"] }

[dev-dependencies]
futures = { workspace = true, features = ["async-await"] }
pretty_assertions = { workspace = true }
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / manifest
            path.parent.mkdir(parents=True)
            path.write_text(original)
            subprocess.run(["git", "apply", f"--include={manifest}", host_patch], cwd=tmp, check=True)
            patched = tomllib.loads(path.read_text())

        expected = tomllib.loads(original)
        desktop_v8 = expected["dependencies"].pop("v8")
        expected["target"] = {
            'cfg(not(target_os = "ios"))': {"dependencies": {"v8": desktop_v8}},
            'cfg(target_os = "ios")': {"dependencies": {"v8": {"workspace": True}}},
        }
        self.assertEqual(patched, expected)

    def test_discover_missing_revision_without_rebuilding_older_packages(self):
        published = [release("0.170.0", 2), release("0.171.0", 1)]
        tags = [{"tagName": "rust-v" + v} for v in ("0.170.0", "0.171.0", "0.172.0")]
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            with patch.object(sync, "releases", return_value=published), patch.object(sync, "gh_json", return_value=tags), patch.dict(os.environ, GITHUB_OUTPUT=str(output)):
                sync.discover("test/repo", "")
            self.assertIn('"version":"0.171.0"', output.read_text())
            self.assertIn('"version":"0.172.0"', output.read_text())
            self.assertNotIn('"version":"0.170.0"', output.read_text())

    def test_voice_revision_for_existing_upstream_release(self):
        self.assertEqual(package_revision("0.173.0"), 2)
        self.assertEqual(package_revision("0.174.0"), 1)
        self.assertEqual(package_revision("0.177.4"), 2)
        self.assertEqual(package_revision("0.178.0"), 1)

    def test_older_voice_builds_are_available_by_request(self):
        versions = ["0.173.0", "0.177.4", "0.178.0"]
        published = [release(v, 1) for v in versions[:2]]
        tags = [{"tagName": "rust-v" + v} for v in versions]
        with tempfile.TemporaryDirectory() as tmp, patch.object(sync, "releases", return_value=published):
            output = Path(tmp) / "output"
            with patch.dict(os.environ, GITHUB_OUTPUT=str(output)):
                with patch.object(sync, "gh_json", return_value=tags):
                    sync.discover("test/repo", "")
                with patch.object(sync, "gh_json", return_value={"draft": False, "prerelease": False}):
                    sync.discover("test/repo", "rust-v0.177.4")
            scheduled, requested = [json.loads(line.removeprefix("pending=")) for line in output.read_text().splitlines()]
            self.assertEqual([item["version"] for item in scheduled], ["0.178.0"])
            self.assertEqual([item["version"] for item in requested], ["0.177.4"])

    def test_publish_latest_revision_once_and_ignore_stale_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            artifacts = Path(tmp)
            for rev in (1, 2):
                (artifacts / package_name("0.171.0", rev)).touch()
            existing = [release("0.171.0", 1)]
            with patch.object(sync, "releases", return_value=existing), patch.object(sync, "publish_release") as publish_release:
                self.assertEqual(sync.publish("test/repo", artifacts), 0)
                self.assertEqual(publish_release.call_count, 1)
                self.assertTrue(publish_release.call_args.args[-1])
                existing.append(release("0.171.0", 2))
                self.assertEqual(sync.publish("test/repo", artifacts), 0)
                self.assertEqual(publish_release.call_count, 1)
            self.assertEqual(package_revision("0.172.0"), 1)
