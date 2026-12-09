#!/usr/bin/env bash
# 自动取证的对外契约：FORCE、无误报、发布窗口、冷却、只读与包结构。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"
. "$HERE/lib/auto-fixtures.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

auto_setup_environment
export TRIGGER_INTERVAL_SECONDS=0

# 1. 无触发：低水位下不得生成新包。
auto_fresh_run
auto_run
assert_eq "$(auto_pack_count)" "0"
assert_dir "$STATE_DIR"

# 2. 容器不在运行（发布窗口）：即使 FORCE 也直接退出、不计数、不生成包。
auto_fresh_run
printf 'false\n' > "$CONTAINER_RUNNING_FILE"
INCIDENT_CAPTURE_FORCE=1 auto_run
assert_eq "$(auto_pack_count)" "0"
if find "$STATE_DIR" -type f \
    \( -name '*.count' -o -name '*.last' -o -name '*.prev' -o -name '*.since' \) \
    2>/dev/null | grep -q .; then
    fail "stopped container must not update watchdog state"
fi
if grep -Eq '^docker (kill|logs)' "$STUB_CALLS"; then
    fail "stopped container must not be signalled or queried for logs"
fi

# 3. FORCE 绕过阈值：生成 canonical auto 包，复用 T1 目录与 MANIFEST 契约。
auto_fresh_run
INCIDENT_CAPTURE_FORCE=1 auto_run
assert_eq "$(auto_pack_count)" "1"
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
assert_contains "$pack/app/threaddump.log" "Full thread dump"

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

# 4. 线程栈为空时不能记成已采集证据。
auto_fresh_run
touch "$EMPTY_THREADDUMP_FILE"
INCIDENT_CAPTURE_FORCE=1 auto_run
pack="$(readlink -f "$INCIDENT_ROOT/latest")"
assert_contains "$pack/missing.txt" "threaddump:"
grep -Eq '^  - threaddump: .+' "$pack/MANIFEST.txt" \
    || fail "MANIFEST must record the empty thread dump reason"
if grep -Eq '^  - app/threaddump\.log$' "$pack/MANIFEST.txt"; then
    fail "empty thread dump must not be recorded as included"
fi

# 5. 健康检查达到阈值：触发一次；随后的同源触发被冷却压制。
auto_fresh_run
printf 'fail\n' > "$HEALTH_RESULT_FILE"
export HEALTH_FAIL_THRESHOLD=1
auto_run
assert_eq "$(auto_pack_count)" "1"
first="$(readlink -f "$INCIDENT_ROOT/latest")"
assert_contains "$first/MANIFEST.txt" "trigger: auto:health"
auto_run
assert_eq "$(auto_pack_count)" "1"
assert_symlink_to "$INCIDENT_ROOT/latest" "$(basename "$first")"

# 6. 五类触发各自冷却：health 仍在冷却时，CPU 达到阈值仍能生成新包。
printf 'cpu  1100 200 200 400 60 20 20 0 0 0\n' > "$PROC_STAT_FILE"
export CPU_THRESHOLD=50
export CPU_SUSTAIN_MIN=1
auto_run
assert_eq "$(auto_pack_count)" "2"
second="$(readlink -f "$INCIDENT_ROOT/latest")"
assert_contains "$second/MANIFEST.txt" "trigger: auto:cpu"

# 7. 上一轮未结束时跳过，避免 cron 重叠放大故障。
if command -v flock >/dev/null 2>&1; then
    auto_fresh_run
    mkdir -p "$STATE_DIR"
    ( flock -n 9 && sleep 2 ) 9>"$STATE_DIR/auto-capture.lock" &
    lock_pid=$!
    sleep 0.2
    INCIDENT_CAPTURE_FORCE=1 auto_run
    assert_eq "$(auto_pack_count)" "0"
    wait "$lock_pid"
fi

# 8. 单次取证受预算约束：挂起的 docker logs 不能拖住 cron。
auto_fresh_run
make_stub "$tmp/bin/slow-docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  inspect) cat "$CONTAINER_RUNNING_FILE" ;;
  kill) exit 0 ;;
  logs) sleep 5 ;;
  *) exit 0 ;;
esac
STUB
started="$(date +%s)"
CAPTURE_BUDGET_SECONDS=2 DOCKER_BIN="$tmp/bin/slow-docker" \
    INCIDENT_CAPTURE_FORCE=1 auto_run
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -le 10 ] || fail "auto capture exceeded budget: ${elapsed}s"
assert_eq "$(auto_pack_count)" "1"
pack="$(readlink -f "$INCIDENT_ROOT/latest")"
assert_contains "$pack/missing.txt" "取证耗时预算"

echo "PASS: auto capture honours FORCE, release windows, cooldown and stays read-only"
