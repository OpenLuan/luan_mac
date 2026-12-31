#!/usr/bin/env bash
# Isolated regression tests for run_cli_temp.sh duplicate-start side effects.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_SCRIPT="$SCRIPT_DIR/../scripts/run_cli_temp.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/run-cli-temp-test.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

export MOCK_CURL_LOG="$TEST_ROOT/curl.log"
mock_curl() {
    printf '%s\n' "$*" >>"$MOCK_CURL_LOG"
    return "${MOCK_CURL_RESULT:-1}"
}
export -f mock_curl
curl() { mock_curl "$@"; }
export -f curl

RUNTIME="$TEST_ROOT/runtime"
mkdir -p "$RUNTIME"
: >"$RUNTIME/core.lua"
BIN="$(command -v true)"
# Bash may resolve true as a builtin; use the real no-op executable.
if [ ! -x "$BIN" ]; then BIN=/usr/bin/true; fi

# A live PID must be rejected before runtime symlink replacement or curl check.
LIVE_DOCROOT="$TEST_ROOT/live-docroot"
mkdir -p "$LIVE_DOCROOT"
ln -s "$TEST_ROOT/stale-runtime" "$LIVE_DOCROOT/runtime"
printf '%s\n' "$$" >"$LIVE_DOCROOT/cli.pid"
if DOCROOT="$LIVE_DOCROOT" RUNTIME_DIR="$RUNTIME" LUAN_BIN="$BIN" \
    MOCK_CURL_RESULT=1 bash "$RUN_SCRIPT" --port 19871 >"$TEST_ROOT/live.out" 2>&1; then
    echo "FAIL: live PID was not rejected" >&2
    exit 1
fi
[ "$(readlink "$LIVE_DOCROOT/runtime")" = "$TEST_ROOT/stale-runtime" ] || {
    echo "FAIL: runtime symlink changed before live-PID rejection" >&2
    exit 1
}
[ ! -e "$MOCK_CURL_LOG" ] || {
    echo "FAIL: port check ran despite live-PID rejection" >&2
    exit 1
}

grep -q "document root already has a live process" "$TEST_ROOT/live.out"

# A busy port must be rejected before creating a previously absent DOCROOT.
BUSY_DOCROOT="$TEST_ROOT/busy-docroot"
if DOCROOT="$BUSY_DOCROOT" RUNTIME_DIR="$RUNTIME" LUAN_BIN="$BIN" \
    MOCK_CURL_RESULT=0 bash "$RUN_SCRIPT" --port 19872 >"$TEST_ROOT/busy.out" 2>&1; then
    echo "FAIL: busy port was not rejected" >&2
    exit 1
fi
[ ! -e "$BUSY_DOCROOT" ] || {
    echo "FAIL: DOCROOT was created before busy-port rejection" >&2
    exit 1
}

grep -q "already serves HTTP" "$TEST_ROOT/busy.out"

# Real kernel locking rejects concurrent setup, then recovers after SIGKILL.
python3 "$SCRIPT_DIR/../tests/StartupLockTests.py" "$RUN_SCRIPT" \
    "$TEST_ROOT/locked-docroot" "$RUNTIME" "$BIN"

# A successful isolated launch refreshes runtime and releases the setup lock.
CLEAN_DOCROOT="$TEST_ROOT/clean-docroot"
DOCROOT="$CLEAN_DOCROOT" RUNTIME_DIR="$RUNTIME" LUAN_BIN="$BIN" \
    MOCK_CURL_RESULT=1 bash "$RUN_SCRIPT" --port 19873 >"$TEST_ROOT/clean.out" 2>&1
[ "$(readlink "$CLEAN_DOCROOT/runtime")" = "$RUNTIME" ]
[ -s "$CLEAN_DOCROOT/cli.pid" ]
python3 -c 'import fcntl,sys; f=open(sys.argv[1], "a"); fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)' "$CLEAN_DOCROOT/.cli-start.flock"

printf '%s\n' "PASS: duplicate rejection preserves runtime; successful setup refreshes runtime and releases lock"
