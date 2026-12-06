#!/usr/bin/env bash
# Compile production pipe readers and launch logs without starting the app or service.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$(mktemp -d "${TMPDIR:-/tmp}/luan-child-output.XXXXXX")"
trap 'rm -rf "$BUILD"' EXIT
swiftc -DCHILD_OUTPUT_TEST -swift-version 6 "$ROOT/LuanMac/LuaRunner.swift" "$ROOT/tests/ChildOutputTests.swift" -o "$BUILD/test-child-output"
"$BUILD/test-child-output"
