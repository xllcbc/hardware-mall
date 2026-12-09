#!/usr/bin/env bash
# 五类自动触发（health / cpu / load / psi / disk）与阈值、冷却的环境变量覆盖。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

export STUB_CALLS="$tmp/stub.calls"
: > "$STUB_CALLS"

mkdir -p "$tmp/bin" "$tmp/app-logs"
export INCIDENT_ROOT="$tmp/incidents"
export STATE_DIR="$tmp/state"
export APP_LOG_DIR="$tmp/app-logs"
export ENV_FILE="$tmp/no-env"
export CONTAINER="hw-backend"
export MYSQL_PWD="db-secret"
export RELEASE_TAG="auto-trigger-test"
export IMAGE_TAGS="hw-backend:auto-test"
export THREADDUMP_WAIT_SECONDS=0
export CPU_CORES=2

export HEALTH_RESULT_FILE="$tmp/health-result"
export CONTAINER_RUNNING_FILE="$tmp/container-running"
export LOADAVG_FILE="$tmp/loadavg"
export PROC_STAT_FILE="$tmp/proc-stat"
export PRESSURE_CPU_FILE="$tmp/pressure-cpu"
export PRESSURE_IO_FILE="$tmp/pressure-io"
export DISKSTATS_FILE="$tmp/diskstats"
export PROC_NET_DEV_FILE="$tmp/proc-net-dev"

mkdir -p "$tmp/sys/block/sda"
export SYS_BLOCK_DIR="$tmp/sys/block"

# 阈值与持续时间全部用环境变量压到一次采样即可触发，避免测试等待分钟级窗口。
export HEALTH_FAIL_THRESHOLD=1
export CPU_THRESHOLD=50
export CPU_SUSTAIN_MIN=1
export LOAD_MULTIPLIER=1
export LOAD_SUSTAIN_MIN=1
export PSI_IO_THRESHOLD=20
export PSI_CPU_THRESHOLD=20
export PSI_SUSTAIN_MIN=1
export DISK_READ_THRESHOLD_MB=1
export DISK_READ_SUSTAIN_MIN=1
export COOLDOWN_MIN=0

printf 'application log\n' > "$APP_LOG_DIR/application.log"

make_stub "$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
case "$1" in
  inspect) cat "$CONTAINER_RUNNING_FILE" ;;
  logs) printf 'container output\n' ;;
  kill) printf 'signal forwarded\n' ;;
  *) exit 1 ;;
esac
STUB
make_stub "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$STUB_CALLS"
[ "$(cat "$HEALTH_RESULT_FILE")" = "ok" ]
STUB
make_stub "$tmp/bin/mysql" <<'STUB'
#!/usr/bin/env bash
printf 'mysql %s\n' "$*" >> "$STUB_CALLS"
printf 'Id\tUser\tCommand\n'
STUB
make_stub "$tmp/bin/redis-cli" <<'STUB'
#!/usr/bin/env bash
printf 'redis-cli %s\n' "$*" >> "$STUB_CALLS"
printf 'redis_version:7.0.0\n'
STUB
make_stub "$tmp/bin/ss" <<'STUB'
#!/usr/bin/env bash
printf 'ss %s\n' "$*" >> "$STUB_CALLS"
printf 'Total: 1\n'
STUB
make_stub "$tmp/bin/conntrack" <<'STUB'
#!/usr/bin/env bash
printf 'conntrack %s\n' "$*" >> "$STUB_CALLS"
printf 'tcp entry\n'
STUB

export DOCKER_BIN="$tmp/bin/docker"
export CURL_BIN="$tmp/bin/curl"
export MYSQL_BIN="$tmp/bin/mysql"
export REDIS_CLI_BIN="$tmp/bin/redis-cli"
export SS_BIN="$tmp/bin/ss"
export CONNTRACK_BIN="$tmp/bin/conntrack"

low_watermarks() {
    printf 'ok\n' > "$HEALTH_RESULT_FILE"
    printf 'true\n' > "$CONTAINER_RUNNING_FILE"
    printf '0.10 0.10 0.10 1/100 1\n' > "$LOADAVG_FILE"
    printf 'cpu  600 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
    printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$PRESSURE_CPU_FILE"
    printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$PRESSURE_IO_FILE"
    printf '   8       0 sda 100 0 1000 0 0 0 0 0 0 0 0\n' > "$DISKSTATS_FILE"
    printf '  eth0: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0\n' > "$PROC_NET_DEV_FILE"
}

fresh_run() {
    rm -rf "$STATE_DIR" "$INCIDENT_ROOT"
    : > "$STUB_CALLS"
    low_watermarks
}

pack_count() {
    { find "$INCIDENT_ROOT" -maxdepth 1 -mindepth 1 -type d -name '*-auto' 2>/dev/null || true; } | wc -l
}

run_auto() {
    bash "$OPS_DIR/auto-capture.sh" >>"$tmp/stdout" 2>>"$tmp/stderr"
}

assert_latest_trigger() {
    local expected="$1"
    assert_contains "$(readlink -f "$INCIDENT_ROOT/latest")/MANIFEST.txt" "trigger: $expected"
}

# 基线采样只更新状态，不应生成包——这同时给 CPU / 磁盘速率提供上一采样点。
baseline() {
    local before
    before="$(pack_count)"
    run_auto
    assert_eq "$(pack_count)" "$before"
}

# health：连续失败达到 HEALTH_FAIL_THRESHOLD。
fresh_run
baseline
printf 'fail\n' > "$HEALTH_RESULT_FILE"
run_auto
assert_eq "$(pack_count)" "1"
assert_latest_trigger "auto:health"

# COOLDOWN_MIN=0 覆盖默认 30 分钟冷却，允许立即再次取证。
run_auto
assert_eq "$(pack_count)" "2"

# cpu：/proc/stat 增量超过 CPU_THRESHOLD 并持续 CPU_SUSTAIN_MIN。
fresh_run
baseline
printf 'cpu  1100 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
run_auto
assert_eq "$(pack_count)" "1"
assert_latest_trigger "auto:cpu"

# load：load1 超过 CPU_CORES × LOAD_MULTIPLIER 并持续 LOAD_SUSTAIN_MIN。
fresh_run
baseline
printf '9.00 5.00 3.00 1/100 1\n' > "$LOADAVG_FILE"
run_auto
assert_eq "$(pack_count)" "1"
assert_latest_trigger "auto:load"

# psi：io some avg10 超过 PSI_IO_THRESHOLD 并持续 PSI_SUSTAIN_MIN。
fresh_run
baseline
printf 'some avg10=50.00 avg60=30.00 avg300=10.00 total=100\n' > "$PRESSURE_IO_FILE"
run_auto
assert_eq "$(pack_count)" "1"
assert_latest_trigger "auto:psi"

# psi cpu 分支同样可以触发。
fresh_run
baseline
printf 'some avg10=50.00 avg60=30.00 avg300=10.00 total=100\n' > "$PRESSURE_CPU_FILE"
run_auto
assert_eq "$(pack_count)" "1"
assert_latest_trigger "auto:psi"

# disk：磁盘读取速率超过 DISK_READ_THRESHOLD_MB 并持续 DISK_READ_SUSTAIN_MIN。
# 基线已把 1000 扇区记为上一采样点；本轮多读 8192 扇区（4MB），阈值 1MB/s。
fresh_run
baseline
printf '   8       0 sda 100 0 9192 0 0 0 0 0 0 0 0\n' > "$DISKSTATS_FILE"
run_auto
assert_eq "$(pack_count)" "1"
assert_latest_trigger "auto:disk"

echo "PASS: all five triggers fire independently and thresholds are env-overridable"
