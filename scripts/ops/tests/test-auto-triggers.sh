#!/usr/bin/env bash
# 五类自动触发（health / cpu / load / psi / disk）与阈值、冷却的环境变量覆盖。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"
. "$HERE/lib/auto-fixtures.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

auto_setup_environment
export TRIGGER_INTERVAL_SECONDS=0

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

assert_latest_trigger() {
    local expected="$1"
    assert_contains "$(readlink -f "$INCIDENT_ROOT/latest")/MANIFEST.txt" "trigger: $expected"
}

# 基线采样只更新状态，不应生成包——这同时给 CPU / 磁盘速率提供上一采样点。
baseline() {
    local before
    before="$(auto_pack_count)"
    auto_run
    assert_eq "$(auto_pack_count)" "$before"
}

# health：连续失败达到 HEALTH_FAIL_THRESHOLD。
auto_fresh_run
baseline
printf 'fail\n' > "$HEALTH_RESULT_FILE"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_latest_trigger "auto:health"

# COOLDOWN_MIN=0 覆盖默认 30 分钟冷却，允许立即再次取证。
auto_run
assert_eq "$(auto_pack_count)" "2"

# cpu：/proc/stat 增量超过 CPU_THRESHOLD 并持续 CPU_SUSTAIN_MIN。
auto_fresh_run
baseline
printf 'cpu  1100 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_latest_trigger "auto:cpu"

# load：load1 超过 CPU_CORES × LOAD_MULTIPLIER 并持续 LOAD_SUSTAIN_MIN。
auto_fresh_run
baseline
printf '9.00 5.00 3.00 1/100 1\n' > "$LOADAVG_FILE"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_latest_trigger "auto:load"

# psi：io some avg10 超过 PSI_IO_THRESHOLD 并持续 PSI_SUSTAIN_MIN。
auto_fresh_run
baseline
printf 'some avg10=50.00 avg60=30.00 avg300=10.00 total=100\n' > "$PRESSURE_IO_FILE"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_latest_trigger "auto:psi"

# psi cpu 分支同样可以触发。
auto_fresh_run
baseline
printf 'some avg10=50.00 avg60=30.00 avg300=10.00 total=100\n' > "$PRESSURE_CPU_FILE"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_latest_trigger "auto:psi"

# disk：磁盘读取速率超过 DISK_READ_THRESHOLD_MB 并持续 DISK_READ_SUSTAIN_MIN。
# 基线已把 1000 扇区记为上一采样点；本轮多读 8192 扇区（4MB），阈值 1MB/s。
auto_fresh_run
baseline
printf '   8       0 sda 100 0 9192 0 0 0 0 0 0 0 0\n' > "$DISKSTATS_FILE"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_latest_trigger "auto:disk"

# 墙钟持续：首次命中只记起点，未满 required × TRIGGER_INTERVAL_SECONDS 不触发。
export TRIGGER_INTERVAL_SECONDS=1
export CPU_SUSTAIN_MIN=1
auto_fresh_run
baseline
printf 'cpu  1100 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
auto_run
assert_eq "$(auto_pack_count)" "0"
sleep 2
printf 'cpu  1600 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_latest_trigger "auto:cpu"

# /sys/block 不可读时只统计物理整盘：分区与 dm 的同步增长不能把速率放大到阈值。
export SYS_BLOCK_DIR="$tmp/no-sys-block"
export DISK_READ_THRESHOLD_MB=16
auto_fresh_run
printf '   8       0 sda 100 0 1000 0 0 0 0 0 0 0 0\n   8       1 sda1 100 0 1000 0 0 0 0 0 0 0 0\n 253       0 dm-0 100 0 1000 0 0 0 0 0 0 0 0\n' > "$DISKSTATS_FILE"
auto_run
printf '   8       0 sda 100 0 25576 0 0 0 0 0 0 0 0\n   8       1 sda1 100 0 25576 0 0 0 0 0 0 0 0\n 253       0 dm-0 100 0 25576 0 0 0 0 0 0 0 0\n' > "$DISKSTATS_FILE"
auto_run
assert_eq "$(auto_pack_count)" "0"

echo "PASS: all five triggers fire independently and thresholds are env-overridable"
