#!/usr/bin/env bash
# 健康检查连续失败时自动取证，由 root cron 每分钟调用。
# 环境变量：
#   HEALTH_URL      默认 http://127.0.0.1:8080/actuator/health
#   FAIL_THRESHOLD  连续失败次数阈值，默认 2
#   COOLDOWN_MIN    两次取证的最小间隔（分钟），默认 30
#   OUT_ROOT        输出根目录，默认 /var/log/hardware-mall/incidents
# 说明：取证会向 JVM 发送 SIGQUIT 获取线程栈，JVM 不会因此退出。不接入 CI。
set -u

HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8080/actuator/health}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-2}"
COOLDOWN_MIN="${COOLDOWN_MIN:-30}"
OUT_ROOT="${OUT_ROOT:-/var/log/hardware-mall/incidents}"
STATE_DIR="${STATE_DIR:-/var/lib/hardware-mall/watchdog}"
CONTAINER="${CONTAINER:-hw-backend}"

mkdir -p "$OUT_ROOT" "$STATE_DIR" || exit 1
COUNT_FILE="$STATE_DIR/fail-count"
LAST_FILE="$STATE_DIR/last-capture"

# 容器不在运行（发布中/已停止）时不计失败
if ! docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; then
    echo 0 > "$COUNT_FILE"
    exit 0
fi

if curl -fsS -m 5 -o /dev/null "$HEALTH_URL"; then
    echo 0 > "$COUNT_FILE"
    exit 0
fi

fails=$(( $(cat "$COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
echo "$fails" > "$COUNT_FILE"
[ "$fails" -lt "$FAIL_THRESHOLD" ] && exit 0

now=$(date +%s)
last=$(cat "$LAST_FILE" 2>/dev/null || echo 0)
if [ $((now - last)) -lt $((COOLDOWN_MIN * 60)) ]; then
    exit 0
fi
echo "$now" > "$LAST_FILE"

DIR="$OUT_ROOT/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"

{
    date -Is
    uptime
    free -h
    df -h
    vmstat 1 3
    ps -eo pid,rss,comm --sort=-rss | head -20
    ss -s
} > "$DIR/system.txt" 2>&1

{
    docker system df
    docker stats --no-stream
    iostat -x 1 2 2>/dev/null || true
} > "$DIR/runtime.txt" 2>&1

# JRE 镜像通常没有 jcmd/jstack；SIGQUIT 会把线程栈打到容器 stdout
docker kill --signal=3 "$CONTAINER" >/dev/null 2>&1
sleep 3
docker logs --tail 20000 "$CONTAINER" > "$DIR/backend-threaddump.log" 2>&1
docker logs --tail 5000 "$CONTAINER" > "$DIR/backend-tail.log" 2>&1

ENV_FILE=/opt/hardware-mall/.env
if command -v mysql >/dev/null 2>&1 && [ -f "$ENV_FILE" ]; then
    DB_USER=$(grep -E '^DB_USERNAME=' "$ENV_FILE" | tail -1 | cut -d= -f2-)
    DB_PASS=$(grep -E '^DB_PASSWORD=' "$ENV_FILE" | tail -1 | cut -d= -f2-)
    DB_USER=${DB_USER:-hardware_mall}
    if [ -n "${DB_PASS:-}" ]; then
        MYSQL_PWD="$DB_PASS" mysql -h127.0.0.1 -u"$DB_USER" \
            -e 'SHOW FULL PROCESSLIST' > "$DIR/mysql-processlist.txt" 2>&1
    fi
fi

echo "incident captured: $DIR"
