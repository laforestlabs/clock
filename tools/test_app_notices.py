"""Release notice identity must come from the reviewed inputs, not their names."""

import json
import os
import tempfile
import unittest
from pathlib import Path
from urllib.parse import quote

from tools import app_notices


class AppNoticesTest(unittest.TestCase):
    def test_config_points_at_relocated_sdk_with_unreviewed_archive(self):
        # Same Flutter release label is not enough. Use the SDK identified by
        # this config (including URI escaping), not FLUTTER_ROOT or the cwd.
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            sdk = root / "Flutter SDK + #2"
            (sdk / "packages/flutter").mkdir(parents=True)
            (sdk / "bin/internal").mkdir(parents=True)
            (sdk / "bin/cache").mkdir()
            (sdk / "bin/cache/flutter.version.json").write_text('{"frameworkVersion":"3.41.2"}')
            pin = "flutter_infra_release/flutter/fonts/new-revision/fonts.zip"
            (sdk / "bin/internal/material_fonts.version").write_text(pin)
            (sdk / "bin/cache/material_fonts.stamp").write_text(pin)
            config = root / "designer/.dart_tool/package_config.json"
            config.parent.mkdir(parents=True)
            relative = os.path.relpath(sdk / "packages/flutter", config.parent)
            config.write_text(json.dumps({
                "configVersion": 2, "flutterRoot": sdk.as_uri(), "flutterVersion": "3.41.2",
                "packages": [{"name": "flutter", "rootUri": quote(Path(relative).as_posix())}],
            }))
            with self.assertRaisesRegex(ValueError, "Flutter Material font archive.*new-revision"):
                app_notices.android(root, config)

    def test_lock_does_not_borrow_another_packages_reviewed_archive_hash(self):
        with tempfile.TemporaryDirectory() as temp:
            package = Path(temp) / "renamed-cache-directory"
            package.mkdir()
            package.joinpath("pubspec.yaml").write_text("name: flutter_blue_plus\nversion: 2.3.12\n")
            reviewed, changed = "1" * 64, "2" * 64
            blocks = []
            for name, sha in (("flutter_blue_plus_android", reviewed), ("flutter_blue_plus", changed)):
                blocks.append(f"  {name}:\n    description:\n      name: {name}\n"
                              f'      sha256: "{sha}"\n    source: hosted\n    version: "2.3.12"\n')
            lock = "packages:\n" + "".join(blocks)
            with self.assertRaisesRegex(ValueError, "flutter_blue_plus lockfile sha256"):
                app_notices._check_pub_identity("flutter_blue_plus", package, lock, "2.3.12", reviewed)

    def test_reviewed_lock_cannot_silently_label_a_newer_resolved_package(self):
        with tempfile.TemporaryDirectory() as temp:
            package = Path(temp) / "flutter_blue_plus-2.3.12"
            package.mkdir()
            package.joinpath("pubspec.yaml").write_text("name: flutter_blue_plus\nversion: 2.4.0\n")
            sha = "a" * 64
            lock = ("packages:\n  flutter_blue_plus:\n    description:\n      name: flutter_blue_plus\n"
                    f"      sha256: {sha}\n    source: hosted\n    version: '2.3.12'\n")
            with self.assertRaisesRegex(ValueError, r"resolved package version.*2\.4\.0"):
                app_notices._check_pub_identity("flutter_blue_plus", package, lock, "2.3.12", sha)

    def test_changed_game_lettering_requires_a_new_font_review(self):
        repo = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / "gamekit/fonts").mkdir(parents=True)
            for directory in ("fonts", "core", "gamekit/src", "notices"):
                (root / directory).symlink_to(repo / directory, target_is_directory=True)
            path = Path("gamekit/fonts/game8.font")
            (root / path).write_bytes((repo / path).read_bytes().replace(b"|.", b"|#", 1))
            with self.assertRaisesRegex(ValueError, "Open Sans bitmap sources"):
                app_notices.shared(root)


if __name__ == "__main__":
    unittest.main()
