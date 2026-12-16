#!/usr/bin/env bash
# Compile the production native MCP implementation without launching the app.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$(mktemp -d "${TMPDIR:-/tmp}/luan-native-chrome.XXXXXX")"
trap 'rm -rf "$BUILD"' EXIT
swiftc -parse-as-library -swift-version 5 "$ROOT/LuanMac/NativeChromeMCP.swift" "$ROOT/tests/NativeChromeMCPTests.swift" -o "$BUILD/test-native-chrome"
"$BUILD/test-native-chrome" "$@"
