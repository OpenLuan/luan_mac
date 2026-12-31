#!/usr/bin/env bash
# Build and start the localhost-only test app with the test-only exit handle.
# Paths are supplied by the caller so this script is safe to commit and reuse.
set -euo pipefail

action="${1:-start}"
if [ "$#" -gt 1 ] || ! [[ "$action" =~ ^(prepare|run|ready|start)$ ]]; then
    echo "usage: start_test_app.sh [prepare|run|ready|start] (configuration via environment)" >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

: "${TEST_RUNTIME:?Set TEST_RUNTIME to the deployed runtime path}"
: "${TEST_DOCROOT:?Set TEST_DOCROOT to the test document root}"
: "${DERIVED_DATA:?Set DERIVED_DATA to the Xcode DerivedData path}"
TEST_PORT="${TEST_PORT:-8081}"
TEST_HOST="${TEST_HOST:-127.0.0.1}"
export ACTIVATION_KEY="${ACTIVATION_KEY:-testkey123}"
export JWT_SECRET="${JWT_SECRET:-test_jwt_secret_key_for_ci}"

if [ "${TEST_HOST:-127.0.0.1}" != "127.0.0.1" ]; then
    echo "error: test app must bind to 127.0.0.1" >&2
    exit 1
fi

RESET_TEST_DOCROOT="${RESET_TEST_DOCROOT:-0}"
prepare_document_root() {
if [ "$RESET_TEST_DOCROOT" = "1" ] && { [ -z "${TEST_ADMIN_USER:-}" ] || [ -z "${TEST_ADMIN_PASSWORD:-}" ]; }; then
    echo "error: fresh test docroot requires TEST_ADMIN_USER and TEST_ADMIN_PASSWORD" >&2
    exit 1
fi
if [ "$RESET_TEST_DOCROOT" = "1" ]; then
    # Resolve aliases before the first signal or deletion. Reject dot traversal,
    # persistent QA components, and ancestors of the source/runtime or home.
    validated_docroot="$(python3 - "$TEST_DOCROOT" "$PROJECT_ROOT" "$TEST_RUNTIME" <<'PY'
import os
import sys

raw, project, runtime = sys.argv[1:]
parts = raw.split(os.sep)
target = os.path.realpath(raw)
protected = [os.path.realpath(path) for path in (project, os.path.expanduser('~'))]
# A fresh runtime may intentionally be inside the disposable document root.
# Existing runtime aliases must still protect the source tree they resolve to.
if os.path.lexists(runtime):
    resolved_runtime = os.path.realpath(runtime)
    if os.path.commonpath((target, resolved_runtime)) != target:
        protected.append(resolved_runtime)
unsafe = not os.path.isabs(raw) or any(part in ('.', '..', 'qa') for part in parts)
unsafe = unsafe or 'qa' in target.split(os.sep) or target == os.sep or os.path.islink(raw)
for path in protected:
    unsafe = unsafe or os.path.commonpath((target, path)) == target
if unsafe:
    print('error: refusing unsafe or persistent QA reset: ' + raw, file=sys.stderr)
    sys.exit(1)
print(target)
PY
    )" || exit 1
    TEST_DOCROOT="$validated_docroot"
    export DOCROOT="$TEST_DOCROOT"
fi
if [ -f "$TEST_DOCROOT/cli.pid" ]; then
    old_pid="$(cat "$TEST_DOCROOT/cli.pid" 2>/dev/null || true)"
    if [[ "$old_pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$old_pid" 2>/dev/null; then
        old_command="$(ps -p "$old_pid" -o command= 2>/dev/null || true)"
        if [[ "$old_command" != *"--document-root $TEST_DOCROOT --host $TEST_HOST --port $TEST_PORT"* ]]; then
            echo "error: stale PID belongs to another process; refusing to signal pid $old_pid" >&2
            exit 1
        fi
        kill "$old_pid" 2>/dev/null || true
        for _ in $(seq 1 40); do
            kill -0 "$old_pid" 2>/dev/null || break
            sleep 0.1
        done
        if kill -0 "$old_pid" 2>/dev/null; then
            echo "error: old test app did not stop (pid $old_pid)" >&2
            exit 1
        fi
    fi
    rm -f "$TEST_DOCROOT/cli.pid"
fi

if curl --silent --output /dev/null --connect-timeout 1 --max-time 2 "$BASE_URL/"; then
    echo "error: test port is occupied; refusing reset/deployment" >&2
    exit 1
fi
if [ "$RESET_TEST_DOCROOT" = "1" ]; then
    mkdir -p "$TEST_DOCROOT"
    for entry in "$TEST_DOCROOT"/* "$TEST_DOCROOT"/.[!.]* "$TEST_DOCROOT"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        rm -rf "$entry"
    done
else
    mkdir -p "$TEST_DOCROOT"
fi
}

export LUAN_TEST_ENV=1
# Standalone test apps have no GUI keepalive pipe; never inherit its EOF shutdown hook.
export LUAN_PARENT_PIPE=0
export BASE_URL="http://${TEST_HOST}:${TEST_PORT}"
export SERVICE_PORT="$TEST_PORT"
export FILE_SCAN_TEST_ROOT="${FILE_SCAN_TEST_ROOT:-$TEST_DOCROOT/test-fixtures/file_scan_symlink}"
# The luan CLI target has no NativeChromeMCP (app target only); never let a
# inherited NATIVE_CHROME_MCP_ENABLED=1 make the test env try to reach the
# app's native MCP (wrong token -> 401). The chrome-devtools client falls back
# to the direct CDP path in this env.
export NATIVE_CHROME_MCP_ENABLED=0
export TEST_ADMIN_USER="${TEST_ADMIN_USER:-}"
export TEST_ADMIN_PASSWORD="${TEST_ADMIN_PASSWORD:-}"
export TEST_USER_USER="${TEST_USER_USER:-}"
export TEST_USER_PASSWORD="${TEST_USER_PASSWORD:-}"
# Lua os.getenv returns an empty string as truthy; make legacy suites that
# prefer TEST_EXISTING_* fall back to the freshly initialized admin account.
if [ -z "${TEST_EXISTING_USER:-}" ]; then TEST_EXISTING_USER="$TEST_ADMIN_USER"; fi
if [ -z "${TEST_EXISTING_PASSWORD:-}" ]; then TEST_EXISTING_PASSWORD="$TEST_ADMIN_PASSWORD"; fi
export TEST_EXISTING_USER TEST_EXISTING_PASSWORD

prepare_test_app() {
    prepare_document_root
    if [ "$TEST_RUNTIME" = "$PROJECT_ROOT/runtime" ]; then
        "$SCRIPT_DIR/build_runtime.sh"
    else
        : "${DEPLOY_RUNTIME:?Set DEPLOY_RUNTIME to qa or temporary}"
        "$SCRIPT_DIR/build_runtime.sh"
    fi
    echo "prepared: DOCROOT=$TEST_DOCROOT BASE_URL=$BASE_URL"
}

export RUNTIME_DIR="$TEST_RUNTIME"
export DOCROOT="$TEST_DOCROOT"
export HOST="$TEST_HOST"
export PORT="$TEST_PORT"
export DERIVED_DATA

# run remains foreground; ready is invoked separately by the caller.

register_test_admin() {
    local username="$1" password="$2" code login_code register_body login_body
    [ -n "$username" ] && [ -n "$password" ] || return 0
    register_body="$(python3 -c 'import json,sys; print(json.dumps(dict(username=sys.argv[1],password=sys.argv[2],activation_key=sys.argv[3])))' "$username" "$password" "$ACTIVATION_KEY")" || return 1
    login_body="$(python3 -c 'import json,sys; print(json.dumps(dict(username=sys.argv[1],password=sys.argv[2])))' "$username" "$password")" || return 1
    code="$(curl -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json; charset=utf-8' -d "$register_body" \
        "$BASE_URL/_api/auth/register" || true)"
    case "$code" in
        201|409|403) ;;
        *) echo "error: failed to initialize test admin account (HTTP $code)" >&2; return 1 ;;
    esac
    # Existing accounts must authenticate; a registration conflict is not readiness.
    login_code="$(curl -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json; charset=utf-8' -d "$login_body" \
        "$BASE_URL/_api/auth/login" || true)"
    if [ "$login_code" != "200" ]; then
        echo "error: test admin account cannot login (HTTP $login_code)" >&2
        return 1
    fi
    echo "  test admin account ready: $username"
}

register_test_user() {
    local username="$1" password="$2" admin_user="$3" admin_password="$4" login_body token code payload
    [ -n "$username" ] && [ -n "$password" ] || return 0
    payload="$(python3 -c 'import json,sys; print(json.dumps(dict(username=sys.argv[1],password=sys.argv[2])))' "$admin_user" "$admin_password")" || return 1
    login_body="$(curl -sS --connect-timeout 2 --max-time 5 -X POST -H 'Content-Type: application/json; charset=utf-8' \
        -d "$payload" "$BASE_URL/_api/auth/login")" || return 1
    token="$(printf '%s' "$login_body" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("token", ""))')" || return 1
    [ -n "$token" ] || { echo 'error: failed to login test admin for user initialization' >&2; return 1; }
    payload="$(python3 -c 'import json,sys; print(json.dumps(dict(username=sys.argv[1],password=sys.argv[2],role="user")))' "$username" "$password")" || return 1
    code="$(curl -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json; charset=utf-8' -H "Cookie: luan_token=$token" \
        -d "$payload" "$BASE_URL/_api/users" || true)"
    case "$code" in
        201|409) ;;
        *) echo "error: failed to initialize test user account (HTTP $code)" >&2; return 1 ;;
    esac
    payload="$(python3 -c 'import json,sys; print(json.dumps(dict(username=sys.argv[1],password=sys.argv[2])))' "$username" "$password")" || return 1
    code="$(curl -sS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json; charset=utf-8' -d "$payload" "$BASE_URL/_api/auth/login" || true)"
    [ "$code" = '200' ] || { echo "error: test user cannot login (HTTP $code)" >&2; return 1; }
    echo "  test user account ready: $username"
}

ready_test_app() {
    local pid code
    for _ in $(seq 1 120); do
        pid="$(cat "$TEST_DOCROOT/cli.pid" 2>/dev/null || true)"
        if [ -z "$pid" ]; then
            sleep 0.25
            continue
        fi
        if ! [[ "$pid" =~ ^[1-9][0-9]*$ ]] || ! kill -0 "$pid" 2>/dev/null; then
            echo "error: test CLI is not running; inspect the caller's process logs" >&2
            return 1
        fi
        # cli.pid is published immediately before exec. A live shell PID can
        # legitimately appear here; never signal it or initialize accounts until
        # the CLI command and HTTP listener are both verified.
        if [[ "$(ps -p "$pid" -o command= 2>/dev/null || true)" != *"--document-root $TEST_DOCROOT --host $TEST_HOST --port $TEST_PORT"* ]]; then
            sleep 0.25
            continue
        fi
        code="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 "$BASE_URL/" || true)"
        if [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
            register_test_admin "$TEST_ADMIN_USER" "$TEST_ADMIN_PASSWORD" || return 1
            register_test_user "$TEST_USER_USER" "$TEST_USER_PASSWORD" "$TEST_ADMIN_USER" "$TEST_ADMIN_PASSWORD" || return 1
            echo "ready: PID=$pid BASE_URL=$BASE_URL HTTP=$code"
            return 0
        fi
        sleep 0.25
    done
    echo "error: test app readiness timed out; inspect the caller's process logs" >&2
    return 1
}

case "$action" in
    prepare) prepare_test_app ;;
    run) exec "$SCRIPT_DIR/run_cli_temp.sh" --docroot "$TEST_DOCROOT" --port "$TEST_PORT" --host "$TEST_HOST" ;;
    ready) ready_test_app ;;
    start)
        prepare_test_app
        exec "$SCRIPT_DIR/run_cli_temp.sh" --docroot "$TEST_DOCROOT" --port "$TEST_PORT" --host "$TEST_HOST"
        ;;
esac
