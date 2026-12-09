#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

export INCIDENT_ROOT="$tmp/incidents"
export DOCKER_BIN="$tmp/no-docker"
export JOURNALCTL_BIN="$tmp/no-journalctl"
export MYSQL_BIN="$tmp/no-mysql"
export REDIS_CLI_BIN="$tmp/no-redis-cli"
export SS_BIN="$tmp/no-ss"
export CONNTRACK_BIN="$tmp/no-conntrack"
export ENV_FILE="$tmp/no-env"
export SAR_DIR="$tmp/no-sar"
export APP_LOG_DIR="$tmp/app-logs"
export APP_LOG_MAX_BYTES=30

mkdir -p "$APP_LOG_DIR"

# 当前日志始终复制；窗口内的轮转文件复制；窗口外（前后 1 小时余量之外）不复制。
printf 'CURRENT-15-BYTES' > "$APP_LOG_DIR/application.log"
printf 'INSIDE-ROTATED-30-BYTES-0123456789' > "$APP_LOG_DIR/application.2026-12-09.0.log.gz"
printf 'OUTSIDE-ROTATED-SHOULD-NOT-COPY' > "$APP_LOG_DIR/application.2026-12-01.0.log.gz"
touch -d "2026-12-09 10:50:00" "$APP_LOG_DIR/application.log"
touch -d "2026-12-09 10:30:00" "$APP_LOG_DIR/application.2026-12-09.0.log.gz"
touch -d "2026-12-01 10:30:00" "$APP_LOG_DIR/application.2026-12-01.0.log.gz"

bash "$OPS_DIR/manual-capture.sh" \
    --since "2026-12-09 10:00:00" \
    --until "2026-12-09 11:00:00" \
    >/dev/null 2>"$tmp/stderr"

pack="$(readlink -f "$INCIDENT_ROOT/latest")"

assert_file "$pack/app/application.log"
assert_file "$pack/app/application.2026-12-09.0.log.gz"
assert_no_path "$pack/app/application.2026-12-01.0.log.gz"
assert_contains "$pack/app/window.txt" "2026-12-09T10:00:00"
assert_contains "$pack/app/window.txt" "2026-12-09T11:00:00"

# 30 字节上限：当前文件完整保留，窗口内轮转文件只保留剩余字节的尾部。
source_current_size="$(stat -c '%s' "$APP_LOG_DIR/application.log")"
remaining=$((30 - source_current_size))
current_size="$(stat -c '%s' "$pack/app/application.log")"
[ "$current_size" -eq "$source_current_size" ] \
    || fail "current application.log should be complete, got $current_size bytes"

rotated_size="$(stat -c '%s' "$pack/app/application.2026-12-09.0.log.gz")"
[ "$rotated_size" -eq "$remaining" ] \
    || fail "rotated log should be truncated to $remaining bytes, got $rotated_size"

expected_tail="$(tail -c "$remaining" "$APP_LOG_DIR/application.2026-12-09.0.log.gz")"
actual_tail="$(cat "$pack/app/application.2026-12-09.0.log.gz")"
assert_eq "$actual_tail" "$expected_tail"

total="$(find "$pack/app" -maxdepth 1 -type f -name 'application*' -printf '%s\n' \
    | awk '{s+=$1} END{print s}')"
[ "$total" -le 30 ] || fail "app export exceeded cap: $total bytes"

assert_contains "$pack/app/log-files.txt" "yes: 原 34 字节，保留尾部 $remaining 字节"
assert_contains "$pack/MANIFEST.txt" "truncated:"
grep -Eq '^  - app/application\.2026-12-09\.0\.log\.gz: .+' "$pack/MANIFEST.txt" \
    || fail "MANIFEST did not record the truncated app log"

echo "PASS: app logs are windowed, capped and truncation is recorded"
