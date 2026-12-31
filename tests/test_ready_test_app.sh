#!/usr/bin/env bash
# Reproduce ready observing the launcher PID before its exec completes.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ready-test.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT
printf '%s\n' "$$" >"$ROOT/cli.pid"
export READY_TEST_ROOT="$ROOT"
export TEST_DOCROOT="$ROOT" TEST_RUNTIME="$SCRIPT_DIR/../runtime" DERIVED_DATA="$ROOT/derived"
export TEST_ADMIN_USER='' TEST_ADMIN_PASSWORD='' TEST_USER_USER='' TEST_USER_PASSWORD=''
ps() {
    local n=0
    [ ! -f "$READY_TEST_ROOT/ps-count" ] || n="$(cat "$READY_TEST_ROOT/ps-count")"
    n=$((n + 1))
    printf '%s\n' "$n" >"$READY_TEST_ROOT/ps-count"
    if [ "$n" -eq 1 ]; then
        printf '%s\n' '/bin/bash run_cli_temp.sh --docroot pending'
    else
        printf 'luan --document-root %s --host 127.0.0.1 --port 8081\n' "$TEST_DOCROOT"
    fi
}
curl() {
    [ "$(cat "$READY_TEST_ROOT/ps-count")" -ge 2 ] || { echo 'HTTP checked before exec verification' >&2; return 1; }
    printf '200'
}
export -f ps curl
bash "$SCRIPT_DIR/../scripts/start_test_app.sh" ready >"$ROOT/ready.out" 2>&1
grep -q 'ready: PID=' "$ROOT/ready.out"
[ "$(cat "$ROOT/ps-count")" -eq 2 ]
printf '%s\n' 'PASS: ready waits through the pre-exec PID window before checking HTTP'

# Unsafe reset aliases must fail before touching a persistent root or the network.
mkdir -p "$ROOT/qa" "$ROOT/safe-reset" "$ROOT/runtime"
printf '%s\n' 'preserve' >"$ROOT/qa/evidence"
printf '%s\n' 'preserve' >"$ROOT/parent-evidence"
ln -s "$ROOT" "$ROOT/alias"
ln -s "$ROOT/qa" "$ROOT/direct-qa"
curl() { printf '%s\n' 'called' >>"$READY_TEST_ROOT/reset-curl"; return 0; }
export -f curl
for target in "$ROOT/qa/." "$ROOT/qa/.." "$ROOT/alias/qa" "$ROOT/direct-qa" "$ROOT/qa/subdir" /; do
    if TEST_DOCROOT="$target" RESET_TEST_DOCROOT=1 TEST_ADMIN_USER=fixture TEST_ADMIN_PASSWORD=fixture \
        bash "$SCRIPT_DIR/../scripts/start_test_app.sh" prepare >"$ROOT/reset.out" 2>&1; then
        echo 'FAIL: unsafe reset was accepted' >&2
        exit 1
    fi
    grep -q 'refusing unsafe or persistent QA reset' "$ROOT/reset.out"
    [ ! -e "$ROOT/reset-curl" ]
    [ "$(cat "$ROOT/qa/evidence")" = preserve ]
    [ "$(cat "$ROOT/parent-evidence")" = preserve ]
done
# A legitimate isolated path passes validation, then the busy-port guard stops it.
if TEST_DOCROOT="$ROOT/safe-reset" RESET_TEST_DOCROOT=1 TEST_ADMIN_USER=fixture TEST_ADMIN_PASSWORD=fixture \
    bash "$SCRIPT_DIR/../scripts/start_test_app.sh" prepare >"$ROOT/reset.out" 2>&1; then
    echo 'FAIL: busy-port preparation was accepted' >&2
    exit 1
fi
grep -q 'test port is occupied' "$ROOT/reset.out"
[ -s "$ROOT/reset-curl" ]
printf '%s\n' 'PASS: reset rejects QA aliases and traversal before side effects; isolated path reaches port guard'
