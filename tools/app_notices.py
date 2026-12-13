"""Collect the notices not supplied by Flutter's package licence registry.

The release tools pass the repository root and Pub's resolved package_config.
No network, installed Open Sans, font rasterization or Gradle build is needed.
"""

from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from urllib.parse import urljoin, urlsplit
from urllib.request import url2pathname


# These are the checked-in inputs AND the tables actually linked into both
# products. The authoring TTFs are identified separately in open-sans-credits.
_BITMAP_SHA = "42c098d8787d765ea313144c83cde5dc7de927d6404a0c0bdfc0947b771a3fe2"
_OPEN_SANS_LICENSE_SHA = "3ddf9be5c28fe27dad143a5dc76eea25222ad1dd68934a047064e56ed2fa40c5"

# SHA-256 of the authoritative storage.googleapis.com archive (authoring only):
# e56fa8e9bb4589fde964be3de451f3e5b251e4a1eafb1dc98d94add034dd5a86.
# The two member hashes are sufficient at build time; don't fetch the zip.
_MATERIAL_PIN = "flutter_infra_release/flutter/fonts/3012db47f3130e62f7cc0beabff968a33cbec8d8/fonts.zip"
_MATERIAL_FONT_SHA = "d9865b671a09d683d13a863089d8825e0f61a37696ce5d7d448bc8023aa62453"
_MATERIAL_LICENSE_SHA = "be698262aecd042c0de6f886cc0af622f8def446462026992cc530275d8a9e74"

# pub.dev release archive identities, not names inferred from cache directories.
# Other platforms are resolved by Pub but not the Android implementation.
_BLUETOOTH = {
    "flutter_blue_plus": (
        "FlutterBluePlus", "2.3.12",
        "5389f2b85305d0e03b025de7a92ec86137440b5108744f1017645ff67c5f2dcc",
    ),
    "flutter_blue_plus_android": (
        "FlutterBluePlus — Android implementation", "9.0.3",
        "5f1db477d442974c516196718e2ab66e3601e9a2de271bddde9368c1a85e6e64",
    ),
    "flutter_blue_plus_platform_interface": (
        "FlutterBluePlus — platform interface", "9.0.3",
        "9378ed463673ab51e7ab72cf4bad3633b134182ca184ddcc598d6f7474ada993",
    ),
}
# All three reviewed tarballs have identical LICENSE (also LICENSE.md) and NOTICE.md.
_BLUETOOTH_LICENSE_SHA = "4e9fdd16a0edc883f133a5ef0158165c85fd1f88e93b2422e0f3c316d4cbd6d1"
_BLUETOOTH_NOTICE_SHA = "86127f4de3a2f8d499c4becbcdefadb542ef5d3155bfd8161f861dc71cf4f415"


def _require(label: str, actual: str | None, reviewed: str) -> None:
    if actual != reviewed:
        raise ValueError(f"{label}: expected {reviewed!r}, got {actual!r}; "
                         "review the source and its notices before packaging")


def _file_digest(path: Path) -> bytes:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(128 * 1024), b""):
            digest.update(block)
    return digest.digest()


def _reviewed_bytes(path: Path, reviewed: str, label: str) -> bytes:
    data = path.read_bytes()
    _require(f"{label} SHA-256", hashlib.sha256(data).hexdigest(), reviewed)
    return data


def shared(root: Path) -> list[dict]:
    """Open Sans notices for the native renderer and retained games."""
    digest = hashlib.sha256()
    sources = [*root.glob("fonts/display*.font"), *root.glob("core/src/fonts/font_display*.c"),
               root / "gamekit/fonts/game8.font", root / "gamekit/src/font_game8.c"]
    for path in sorted(sources, key=lambda p: p.as_posix()):
        digest.update(path.relative_to(root).as_posix().encode("utf-8"))
        digest.update(b"\0")
        digest.update(_file_digest(path))
    _require("Open Sans bitmap sources and compiled glyph tables", digest.hexdigest(), _BITMAP_SHA)

    notices = root / "notices/shared"
    return [{
        "id": "open-sans", "title": "Open Sans — display and game lettering",
        "version": "1.10", "scope": "shared",
        "summary": (
            "Designed by Steve Matteson at Ascender Corporation; digitized data copyright Google "
            "Corporation. Mirror Designer and the mirror firmware use modified bitmap cuts from "
            "Fedora’s Open Sans 1.10 (Apache-2.0), not the original TrueType files. The project "
            "rasterized and reviewed Bold and Light at fixed panel sizes, repaired strokes and "
            "spacing, and aligned Semibold clock numerals. The retained games’ game8 face keeps "
            "eight-pixel display-thin lettering with separate hand-drawn score digits. The "
            "accompanying credits identify the three inputs by SHA-256 and describe the changes."
        ),
        "files": [
            ("Credits, exact source fonts and changes", "open-sans-credits.txt",
             (notices / "open-sans-credits.txt").read_bytes()),
            ("Apache License, Version 2.0", "apache-2.0.txt",
             _reviewed_bytes(notices / "Apache-2.0.txt", _OPEN_SANS_LICENSE_SHA,
                             "Open Sans LICENSE.txt")),
        ],
    }]


def _local_uri(config_uri: str, uri: str) -> Path:
    """rootUri is a URI relative to package_config.json, not to the project/cwd."""
    parsed = urlsplit(urljoin(config_uri, uri))
    if parsed.scheme != "file" or parsed.netloc not in ("", "localhost") or parsed.query or parsed.fragment:
        raise ValueError("The notice collector requires local file URIs in package_config.json")
    return Path(url2pathname(parsed.path)).resolve()


def _material_icons(sdk: Path, config_version: str | None) -> dict:
    cache = sdk / "bin/cache"
    sdk_version = json.loads((cache / "flutter.version.json").read_text(encoding="utf-8"))["frameworkVersion"]
    if config_version is not None:
        _require("Flutter SDK version in package_config.json", config_version, sdk_version)
    pin = (sdk / "bin/internal/material_fonts.version").read_text(encoding="utf-8").strip()
    _require("Flutter Material font archive", pin, _MATERIAL_PIN)
    _require("Installed Material font cache stamp",
             (cache / "material_fonts.stamp").read_text(encoding="utf-8").strip(), pin)
    fonts = cache / "artifacts/material_fonts"
    _require("MaterialIcons-Regular.otf SHA-256", _file_digest(fonts / "MaterialIcons-Regular.otf").hex(),
             _MATERIAL_FONT_SHA)
    license_text = _reviewed_bytes(fonts / "MaterialIcons_LICENSE.txt", _MATERIAL_LICENSE_SHA,
                                   "MaterialIcons_LICENSE.txt")
    return {
        "id": "material-icons", "title": "Material Icons", "scope": "android",
        "version": "2022-09-06T15:00:38.819903",
        "summary": (
            "Material Icons by Google. Copyright 2019 Google LLC. All Rights Reserved. "
            f"The Flutter {sdk_version} Android release tree-shakes MaterialIcons-Regular.otf, "
            "subsetting the font and "
            "removing unused glyphs. Google’s general Material Icons guide describes Apache-2.0, "
            "but this Flutter font archive supplies the attached Creative Commons Attribution "
            "4.0 International text for this file.\n\n"
            "Licence: https://creativecommons.org/licenses/by/4.0/\n"
            f"Source font and licence: https://storage.googleapis.com/{pin}"
        ),
        "files": [("Creative Commons Attribution 4.0 International (archive licence)",
                   "material-icons-cc-by-4.0.txt", license_text)],
    }


def _pub_scalar(text: str, key: str) -> str | None:
    # Only simple string scalars at known indentation in Pub's generated lock
    # and the reviewed hosted pubspecs are relevant. Fail closed on other forms.
    match = re.search(rf'''^{re.escape(key)}:[ \t]+(["']?)([^"'\s#]+)\1[ \t]*(?:#[^\n]*)?$''',
                      text, re.MULTILINE)
    return match[2] if match else None


def _check_pub_identity(name: str, package_dir: Path, lock: str, version: str, archive_sha: str) -> None:
    block = re.search(rf"^  {name}:\n((?:    [^\n]*(?:\n|$))+)", lock, re.MULTILINE)
    if not block:
        raise ValueError(f"No {name} package in designer/pubspec.lock")
    for key, value in (("    version", version), ("    source", "hosted"),
                       ("      name", name), ("      sha256", archive_sha)):
        _require(f"{name} lockfile {key.strip()}", _pub_scalar(block[1], key), value)
    # A directory name is not a version, particularly with a local cache mirror.
    manifest = (package_dir / "pubspec.yaml").read_text(encoding="utf-8")
    _require(f"{name} resolved package name", _pub_scalar(manifest, "name"), name)
    _require(f"{name} resolved package version", _pub_scalar(manifest, "version"), version)


def _bluetooth_entry(name: str, package_dir: Path, lock: str) -> dict:
    title, version, archive_sha = _BLUETOOTH[name]
    _check_pub_identity(name, package_dir, lock, version, archive_sha)
    license_text = _reviewed_bytes(package_dir / "LICENSE", _BLUETOOTH_LICENSE_SHA, f"{name}/LICENSE")
    _require(f"{name}/LICENSE.md SHA-256", _file_digest(package_dir / "LICENSE.md").hex(),
             _BLUETOOTH_LICENSE_SHA)
    notice = _reviewed_bytes(package_dir / "NOTICE.md", _BLUETOOTH_NOTICE_SHA, f"{name}/NOTICE.md")
    return {
        "id": name.replace("_", "-"), "title": title, "version": version, "scope": "android",
        "summary": (
            f"Mirror Designer uses {name} for Bluetooth Low Energy. Copyright © 2026 Chip Weinberger. "
            "The package’s FlutterBluePlus License 1.5 and its separate legacy BSD notice are "
            "reproduced unchanged. The latter credits Paul DeMarco, Bosko Popovic, Charles "
            "Weinberger and Thomas Clark (2017–2024); it does not relicense the current package. "
            "For-profit use, including company development or testing, requires a commercial "
            "licence. Providing these notices does not establish eligibility or a commercial grant.\n\n"
            f"Source: https://pub.dev/packages/{name}/versions/{version}"
        ),
        "files": [
            ("FlutterBluePlus License 1.5", "flutter-blue-plus-license.txt", license_text),
            ("Original BSD 3-Clause notice", "flutter-blue-plus-bsd-notice.txt", notice),
        ],
    }


def android(root: Path, package_config: Path) -> list[dict]:
    """Collect the resolved Material Icons and Android FlutterBluePlus notices."""
    package_config = package_config.resolve()
    config_uri = package_config.as_uri()
    config = json.loads(package_config.read_text(encoding="utf-8"))
    if config["configVersion"] != 2:
        raise ValueError("Unsupported Dart package_config version; review package resolution")
    roots = {p["name"]: p["rootUri"] for p in config["packages"]}
    flutter = _local_uri(config_uri, roots["flutter"])
    if flutter.parts[-2:] != ("packages", "flutter"):
        raise ValueError("Resolved Flutter package does not identify a Flutter SDK")
    sdk = flutter.parent.parent
    if "flutterRoot" in config and _local_uri(config_uri, config["flutterRoot"]) != sdk:
        raise ValueError("flutterRoot and the resolved flutter package identify different SDKs")

    material = _material_icons(sdk, config.get("flutterVersion"))
    lock = (root / "designer/pubspec.lock").read_text(encoding="utf-8")
    return [material, *(_bluetooth_entry(name, _local_uri(config_uri, roots[name]), lock)
                        for name in _BLUETOOTH)]
