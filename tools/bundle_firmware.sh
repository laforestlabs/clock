#!/usr/bin/env bash
# Build the application, stage its bytes and legal notices for Android, and
# create firmware/build/release/smart-mirror-VERSION.zip for redistribution.
#
# This is the single sync point behind the guarantee that an APK never ships
# stale firmware: designer/tool/firmware_bundle.gradle (applied into the
# Android build by designer/setup.sh) runs this script before Flutter packs
# assets into the APK. Run it directly for a standalone OTA distribution.
# ESP-IDF rebuilds incrementally; byte-identical staged assets are not rewritten.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ESP_IDF="${ESP_IDF:-$HOME/esp/esp-idf-v5.5}"

# One version per image, before anything is built: the version is what the
# board reports and what an OTA is named for, so an image built from these
# sources under a version another image already claimed cannot be told apart
# from it. This is the Android build's and the OTA build's own gate; the
# firmware's CMakeLists has the same one.
python3 "$ROOT/tools/firmware_version.py" check

# The generated font tables in core/src/fonts are compiled into the image, so
# a fonts/*.font edit must be regenerated before the build sees it.
if ! python3 "$ROOT/tools/fontgen.py" --check >/dev/null 2>&1; then
    echo "bundle_firmware: font tables out of date; regenerating"
    python3 "$ROOT/tools/fontgen.py" >/dev/null
fi

if [ ! -f "$ESP_IDF/export.sh" ]; then
    echo "bundle_firmware: ESP-IDF not found at $ESP_IDF (set ESP_IDF to override)." >&2
    echo "An Android build must bundle current firmware; refusing to silently" >&2
    echo "ship the previously staged image. Install ESP-IDF, or opt out for a" >&2
    echo "one-off build with: ORG_GRADLE_PROJECT_skipFirmwareBundle=1 flutter build apk" >&2
    exit 1
fi
# Non-interactive Gradle shells need not define Bash's completion variables.
export COMP_WORDBREAKS="${COMP_WORDBREAKS-}"
. "$ESP_IDF/export.sh" >/dev/null

idf.py -C "$ROOT/firmware" build

# The packager checks the image's embedded ELF hash, then gives the phone and
# the standalone archive the same image and notice inventory.
cd "$ROOT"
python3 -m tools.notice_bundle firmware

# What the app will ship is the version the tree declares - the other half of
# the guarantee this script exists for, and the half a stale or wrongly named
# staged copy would break without anything else noticing.
python3 "$ROOT/tools/firmware_version.py" check --staged
