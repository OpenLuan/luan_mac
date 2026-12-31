#!/usr/bin/env bash
# Compile and run standalone native Swift regression tests.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TEST_NAME="${1:-}"
shift || true

case "$TEST_NAME" in
    child-output)
        [ "$#" -eq 0 ] || { echo 'usage: test_native.sh child-output' >&2; exit 2; }
        BUILD="$(mktemp -d "${TMPDIR:-/tmp}/luan-child-output.XXXXXX")"
        trap 'rm -rf "$BUILD"' EXIT
        swiftc -DCHILD_OUTPUT_TEST -swift-version 6 \
            "$ROOT/LuanMac/LuaRunner.swift" \
            "$ROOT/tests/ChildOutputTests.swift" \
            -o "$BUILD/test-child-output"
        exec "$BUILD/test-child-output"
        ;;
    native-chrome)
        BUILD="$(mktemp -d "${TMPDIR:-/tmp}/luan-native-chrome.XXXXXX")"
        trap 'rm -rf "$BUILD"' EXIT
        swiftc -parse-as-library -swift-version 5 \
            "$ROOT/LuanMac/NativeChromeMCP.swift" \
            "$ROOT/tests/NativeChromeMCPTests.swift" \
            -o "$BUILD/test-native-chrome"
        exec "$BUILD/test-native-chrome" "$@"
        ;;
    cli-localization)
        [ "$#" -eq 0 ] || { echo 'usage: test_native.sh cli-localization' >&2; exit 2; }
        BUILD="$(mktemp -d "${TMPDIR:-/tmp}/luan-cli-i18n.XXXXXX")"
        trap 'rm -rf "$BUILD"' EXIT
        BUNDLE="$BUILD/LuanLocalization.bundle"
        mkdir -p "$BUNDLE"
        cp "$ROOT/LuanCLI/LocalizationInfo.plist" "$BUNDLE/Info.plist"
        for lang in en zh-Hans; do
            mkdir -p "$BUNDLE/$lang.lproj"
            cp "$ROOT/LuanMac/$lang.lproj/Localizable.strings" "$BUNDLE/$lang.lproj/Localizable.strings"
        done
        swiftc -parse-as-library -swift-version 6 \
            "$ROOT/tests/CLILocalizationTests.swift" \
            -o "$BUILD/test-cli-i18n"
        exec "$BUILD/test-cli-i18n" "$BUNDLE"
        ;;
    *)
        echo 'usage: test_native.sh <child-output|native-chrome|cli-localization> [args]' >&2
        exit 2
        ;;
esac
