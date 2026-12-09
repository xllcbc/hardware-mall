#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

export INCIDENT_ROOT="$tmp/incidents"
export APP_LOG_DIR="$tmp/no-app-logs"
export SAR_DIR="$tmp/no-sar"
isolate_external_tools "$tmp"

run_expect() {
    local expected="$1"
    shift
    set +e
    bash "$OPS_DIR/manual-capture.sh" "$@" >"$tmp/out" 2>"$tmp/err"
    local code=$?
    set -e
    [ "$code" -eq "$expected" ] \
        || fail "expected exit $expected for '$*', got $code: $(cat "$tmp/err")"
}

# 帮助文本不能泄漏后续 shell 代码。
run_expect 0 --help
assert_contains "$tmp/out" "用法:"
assert_not_contains "$tmp/out" "set -euo pipefail"
assert_not_contains "$tmp/out" "SCRIPT_DIR="

# 参数错误必须以非零退出，而不是继续生成包。
run_expect 2 --bogus
run_expect 2 --since
run_expect 2 --since "2026-12-09 12:00:00" --until "2026-12-09 11:00:00"
run_expect 2 --since "not-a-time"

# 显式时间戳冲突必须报错，避免覆盖已有证据。
INCIDENT_TS="20991231-235959" bash "$OPS_DIR/manual-capture.sh" >/dev/null 2>&1
set +e
INCIDENT_TS="20991231-235959" bash "$OPS_DIR/manual-capture.sh" >"$tmp/out" 2>"$tmp/err"
code=$?
set -e
[ "$code" -eq 2 ] || fail "explicit timestamp collision should exit 2, got $code"

assert_dir "$INCIDENT_ROOT/20991231-235959-manual"

echo "PASS: manual capture CLI rejects invalid input and timestamp collisions"
