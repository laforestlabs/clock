#!/usr/bin/env bash
# Flutter uninstalls its test application at teardown. Give it a disposable
# Android project and application ID, never the installed Mirror Designer ID.
set -euo pipefail
if [ "$#" != 1 ]; then echo "usage: $0 ANDROID_DEVICE_ID" >&2; exit 2; fi
tools=$(cd "$(dirname "$0")" && pwd)
designer=$(cd "$tools/../designer" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
cd "$scratch"
id=org.smartmirror.qa.mirror_owner_check
flutter create --empty --no-pub --platforms=android --org org.smartmirror.qa \
    --project-name mirror_owner_check app >/dev/null
cd app
grep -Fq "applicationId = \"$id\"" android/app/build.gradle.kts || {
    echo 'Refusing to install a test package with an unexpected Android ID.' >&2; exit 1;
}
sed "1s/^package com.example.mirror_designer\$/package $id/" "$designer/tool/MainActivity.kt" \
    > android/app/src/main/kotlin/org/smartmirror/qa/mirror_owner_check/MainActivity.kt
mkdir -p integration_test test/support
cp "$tools/android_owner_keystore_case.dart" integration_test/owner_keystore_test.dart
cp "$designer/test/support/panel_check.dart" test/support/
cp "$designer/pubspec.lock" pubspec.lock
cat > pubspec.yaml <<EOF
name: mirror_owner_check
publish_to: none
environment: {sdk: '>=3.4.0 <4.0.0'}
dependencies:
  flutter: {sdk: flutter}
  mirror_designer: {path: "$designer"}
  path_provider: ^2.1.4
dev_dependencies:
  flutter_test: {sdk: flutter}
  integration_test: {sdk: flutter}
EOF
flutter pub get --offline >/dev/null
flutter test --no-pub -d "$1" --reporter expanded integration_test/owner_keystore_test.dart
