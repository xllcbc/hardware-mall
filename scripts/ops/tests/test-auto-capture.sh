#!/usr/bin/env bash
# 自动取证的对外契约：FORCE、无误报、发布窗口、冷却、只读与包结构。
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
export APP_LOG_CONTAINER="hw-backend"
export ENV_FILE="$tmp/no-env"
export CONTAINER="hw-backend"
export MYSQL_PWD="db-secret"
export RELEASE_TAG="auto-test-release"
export IMAGE_TAGS="hw-backend:auto-test"
export THREADDUMP_WAIT_SECONDS=0

# 所有指标都从可覆盖的文件读取，测试不接触真实 /proc。
export HEALTH_RESULT_FILE="$tmp/health-result"
export CONTAINER_RUNNING_FILE="$tmp/container-running"
export LOADAVG_FILE="$tmp/loadavg"
export PROC_STAT_FILE="$tmp/proc-stat"
export PRESSURE_CPU_FILE="$tmp/pressure-cpu"
export PRESSURE_IO_FILE="$tmp/pressure-io"
export DISKSTATS_FILE="$tmp/diskstats"
export PROC_NET_DEV_FILE="$tmp/proc-net-dev"
export CPU_CORES=2

mkdir -p "$tmp/sys/block/sda"
export SYS_BLOCK_DIR="$tmp/sys/block"

printf 'application log\n' > "$APP_LOG_DIR/application.log"
printf 'rotated log\n' > "$APP_LOG_DIR/application.2026-12-09.0.log.gz"

make_stub "$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
case "$1" in
  inspect) cat "$CONTAINER_RUNNING_FILE" ;;
  logs) printf 'container output for %s\n' "${*: -1}" ;;
  kill) printf 'signal forwarded\n' ;;
  *) printf 'unexpected docker call: %s\n' "$*" >&2; exit 1 ;;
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
printf 'Id\tUser\tCommand\n1\troot\tQuery\n'
STUB
make_stub "$tmp/bin/redis-cli" <<'STUB'
#!/usr/bin/env bash
printf 'redis-cli %s\n' "$*" >> "$STUB_CALLS"
printf '# Server\nredis_version:7.0.0\n'
STUB
make_stub "$tmp/bin/ss" <<'STUB'
#!/usr/bin/env bash
printf 'ss %s\n' "$*" >> "$STUB_CALLS"
printf 'Total: 10\nTCP: 4\n'
STUB
make_stub "$tmp/bin/conntrack" <<'STUB'
#!/usr/bin/env bash
printf 'conntrack %s\n' "$*" >> "$STUB_CALLS"
printf 'tcp 6 431999 ESTABLISHED src=10.0.0.1 dst=10.0.0.2\n'
STUB

export DOCKER_BIN="$tmp/bin/docker"
export CURL_BIN="$tmp/bin/curl"
export MYSQL_BIN="$tmp/bin/mysql"
export REDIS_CLI_BIN="$tmp/bin/redis-cli"
export SS_BIN="$tmp/bin/ss"
export CONNTRACK_BIN="$tmp/bin/conntrack"

# 低水位指标 + 健康容器；每次测试从干净状态开始。
low_watermarks() {
    printf 'ok\n' > "$HEALTH_RESULT_FILE"
    printf 'true\n' > "$CONTAINER_RUNNING_FILE"
    printf '0.10 0.10 0.10 1/100 1\n' > "$LOADAVG_FILE"
    printf 'cpu  600 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
    printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$PRESSURE_CPU_FILE"
    printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$PRESSURE_IO_FILE"
    printf '   8       0 sda 100 0 1000 0 0 0 0 0 0 0 0\n' > "$DISKSTATS_FILE"
    printf 'Inter-|   Receive                                                |  Transmit\n face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n  eth0: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0\n' > "$PROC_NET_DEV_FILE"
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

# 1. 无触发：低水位下不得生成新包。
fresh_run
run_auto
assert_eq "$(pack_count)" "0"
assert_dir "$STATE_DIR"

# 2. 容器不在运行（发布窗口）：即使 FORCE 也直接退出、不计数、不生成包。
fresh_run
printf 'false\n' > "$CONTAINER_RUNNING_FILE"
INCIDENT_CAPTURE_FORCE=1 run_auto
assert_eq "$(pack_count)" "0"
if [ -d "$STATE_DIR" ] && find "$STATE_DIR" -type f | grep -q .; then
    fail "stopped container must not update watchdog state"
fi
if grep -Eq '^docker (kill|logs)' "$STUB_CALLS"; then
    fail "stopped container must not be signalled or queried for logs"
fi

# 3. FORCE 绕过阈值：生成 canonical auto 包，复用 T1 目录与 MANIFEST 契约。
fresh_run
INCIDENT_CAPTURE_FORCE=1 run_auto
assert_eq "$(pack_count)" "1"
pack="$(readlink -f "$INCIDENT_ROOT/latest")"
assert_mode "$INCIDENT_ROOT" 700
assert_mode "$pack" 700
for dir in host containers app db cache network; do
    assert_dir "$pack/$dir"
    assert_mode "$pack/$dir" 700
done
assert_file "$pack/MANIFEST.txt"
assert_file "$pack/notes.md"
assert_file "$pack/missing.txt"
assert_mode "$pack/MANIFEST.txt" 600
assert_symlink_to "$INCIDENT_ROOT/latest" "$(basename "$pack")"

# 包内必须包含线程栈、容器日志、MySQL processlist、Redis info、网络统计、系统状态。
for file in host/system.txt containers/hw-backend.log app/threaddump.log \
    app/log-files.txt db/processlist.txt cache/info.txt \
    network/ss-summary.txt network/proc-net-dev.txt network/conntrack.txt; do
    assert_file "$pack/$file"
    assert_nonempty "$pack/$file"
done

assert_contains "$pack/MANIFEST.txt" "trigger: auto:force"
assert_contains "$pack/MANIFEST.txt" "release_tag: auto-test-release"
assert_contains "$pack/MANIFEST.txt" "image_tags: hw-backend:auto-test"
assert_contains "$pack/MANIFEST.txt" "collector_role: ops/auto-capture.sh"
assert_contains "$pack/MANIFEST.txt" "included:"
assert_contains "$pack/notes.md" "## 时间线"

# 自动包只记录应用日志元数据，不复制日志内容。
assert_contains "$pack/app/log-files.txt" "application.log"
assert_contains "$pack/app/log-files.txt" "application.2026-12-09.0.log.gz"
assert_no_path "$pack/app/application.log"
assert_no_path "$pack/app/application.2026-12-09.0.log.gz"

# 线程栈通过 SIGQUIT 获取；不得出现 restart / stop / kill 终止行为。
assert_contains "$STUB_CALLS" "docker kill --signal=SIGQUIT hw-backend"
if grep -Eq '(^| )docker (restart|stop|rm)( |$)' "$STUB_CALLS"; then
    fail "auto capture must not restart, stop or remove containers"
fi
if grep -E '(^| )docker kill ' "$STUB_CALLS" | grep -vFq -- '--signal=SIGQUIT'; then
    fail "auto capture may only signal SIGQUIT to the JVM"
fi

# 4. 健康检查达到阈值：触发一次；随后的同源触发被冷却压制。
fresh_run
printf 'fail\n' > "$HEALTH_RESULT_FILE"
export HEALTH_FAIL_THRESHOLD=1
run_auto
assert_eq "$(pack_count)" "1"
first="$(readlink -f "$INCIDENT_ROOT/latest")"
assert_contains "$first/MANIFEST.txt" "trigger: auto:health"
run_auto
assert_eq "$(pack_count)" "1"
assert_symlink_to "$INCIDENT_ROOT/latest" "$(basename "$first")"

# 5. 五类触发各自冷却：health 仍在冷却时，CPU 达到阈值仍能生成新包。
printf 'cpu  1100 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
export CPU_THRESHOLD=50
export CPU_SUSTAIN_MIN=1
run_auto
assert_eq "$(pack_count)" "2"
second="$(readlink -f "$INCIDENT_ROOT/latest")"
assert_contains "$second/MANIFEST.txt" "trigger: auto:cpu"

echo "PASS: auto capture honours FORCE, release windows, cooldown and stays read-only"
