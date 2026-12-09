#!/usr/bin/env bash
# 自动取证测试共享的临时环境、stub 与断言工具。
# 由 tests/*.sh 在 source test-helpers.sh 之后 source；调用方需先设置 tmp。

auto_setup_environment() {
    export STUB_CALLS="$tmp/stub.calls"
    : > "$STUB_CALLS"

    mkdir -p "$tmp/bin" "$tmp/app-logs" "$tmp/sys/block/sda"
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
    export CPU_CORES=2

    # 所有指标都从可覆盖的文件读取，测试不接触真实 /proc。
    export HEALTH_RESULT_FILE="$tmp/health-result"
    export CONTAINER_RUNNING_FILE="$tmp/container-running"
    export LOADAVG_FILE="$tmp/loadavg"
    export PROC_STAT_FILE="$tmp/proc-stat"
    export PRESSURE_CPU_FILE="$tmp/pressure-cpu"
    export PRESSURE_IO_FILE="$tmp/pressure-io"
    export DISKSTATS_FILE="$tmp/diskstats"
    export PROC_NET_DEV_FILE="$tmp/proc-net-dev"
    export SYS_BLOCK_DIR="$tmp/sys/block"
    export EMPTY_THREADDUMP_FILE="$tmp/no-empty-threaddump"

    make_stub "$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
case "$1" in
  inspect) cat "$CONTAINER_RUNNING_FILE" ;;
  logs)
    case "$*" in
      *'--tail 20000'*)
        if [ ! -e "$EMPTY_THREADDUMP_FILE" ]; then
          printf 'Full thread dump Java HotSpot(TM)\n'
        fi
        ;;
      *) printf 'container output for %s\n' "${*: -1}" ;;
    esac
    ;;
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
    export IP_BIN="$tmp/no-ip"
    export CONNTRACK_BIN="$tmp/bin/conntrack"

    printf 'application log\n' > "$APP_LOG_DIR/application.log"
    printf 'rotated log\n' > "$APP_LOG_DIR/application.2026-12-09.0.log.gz"
}

# 低水位指标 + 健康容器；每次测试从干净状态开始。
auto_low_watermarks() {
    printf 'ok\n' > "$HEALTH_RESULT_FILE"
    printf 'true\n' > "$CONTAINER_RUNNING_FILE"
    printf '0.10 0.10 0.10 1/100 1\n' > "$LOADAVG_FILE"
    printf 'cpu  600 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
    printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$PRESSURE_CPU_FILE"
    printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$PRESSURE_IO_FILE"
    printf '   8       0 sda 100 0 1000 0 0 0 0 0 0 0 0\n' > "$DISKSTATS_FILE"
    printf '  eth0: 1000 10 0 0 0 0 0 0 2000 20 0 0 0 0 0 0\n' > "$PROC_NET_DEV_FILE"
    rm -f "$EMPTY_THREADDUMP_FILE"
}

auto_fresh_run() {
    rm -rf "$STATE_DIR" "$INCIDENT_ROOT"
    : > "$STUB_CALLS"
    auto_low_watermarks
}

auto_pack_count() {
    { find "$INCIDENT_ROOT" -maxdepth 1 -mindepth 1 -type d -name '*-auto' 2>/dev/null || true; } | wc -l
}

auto_run() {
    bash "$OPS_DIR/auto-capture.sh" >>"$tmp/stdout" 2>>"$tmp/stderr"
}
