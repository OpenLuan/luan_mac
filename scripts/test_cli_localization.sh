#!/usr/bin/env bash
# Validate CLI translations without loading Lua or starting a service.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$(mktemp -d "${TMPDIR:-/tmp}/luan-cli-i18n.XXXXXX")"
trap 'rm -rf "$BUILD"' EXIT
BUNDLE="$BUILD/LuanLocalization.bundle"
mkdir -p "$BUNDLE"
cp "$ROOT/LuanCLI/LocalizationInfo.plist" "$BUNDLE/Info.plist"
for lang in en zh-Hans; do
    mkdir -p "$BUNDLE/$lang.lproj"
    cp "$ROOT/LuanMac/$lang.lproj/Localizable.strings" "$BUNDLE/$lang.lproj/Localizable.strings"
done
swiftc -parse-as-library -swift-version 6 "$ROOT/tests/CLILocalizationTests.swift" -o "$BUILD/test-cli-i18n"
"$BUILD/test-cli-i18n" "$BUNDLE"
