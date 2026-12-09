#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT
export STUB_CALLS="$tmp/stub.calls"
: > "$STUB_CALLS"

mkdir -p "$tmp/bin" "$tmp/app-logs" "$tmp/sar"
export INCIDENT_ROOT="$tmp/incidents"
export APP_LOG_DIR="$tmp/app-logs"
export SAR_DIR="$tmp/sar"
export APP_LOG_CONTAINER="hw-backend"
export MYSQL_PWD="db-secret"
export REDIS_PASSWORD="redis-secret"
export ENV_FILE="$tmp/no-env"

printf 'application log\n' > "$APP_LOG_DIR/application.log"
printf 'sar raw\n' > "$tmp/sar/sa09"

make_stub "$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
case "$1" in
  ps)
    case "$*" in
      *'{{.Names}}'*) printf 'hw-backend\nhw-admin\n' ;;
      *) printf 'NAMES\tIMAGE\tSTATUS\tPORTS\nhw-backend\thw-backend:test\tUp 1 hour\t8080/tcp\nhw-admin\thw-admin:test\tUp 1 hour\t80/tcp\n' ;;
    esac
    ;;
  stats) printf 'hw-backend\t0.1%%\t100MiB / 2GiB\n' ;;
  inspect)
    case "$*" in
      *'Config.Image'*) printf 'hw-backend:test\n' ;;
      *'range .Mounts'*) printf '%s\n' "$APP_LOG_DIR" ;;
      *) printf '[{"Name":"hw-backend"}]\n' ;;
    esac
    ;;
  logs) printf 'container log for %s\n' "${*: -1}" ;;
  *) printf 'unsupported docker call: %s\n' "$*" >&2; exit 1 ;;
esac
STUB
make_stub "$tmp/bin/journalctl" <<'STUB'
#!/usr/bin/env bash
printf 'journalctl %s\n' "$*" >> "$STUB_CALLS"
printf 'journal entry\n'
STUB
make_stub "$tmp/bin/mysql" <<'STUB'
#!/usr/bin/env bash
printf 'mysql %s\n' "$*" >> "$STUB_CALLS"
printf 'Variable_name\tValue\nmax_connections\t151\n'
STUB
make_stub "$tmp/bin/redis-cli" <<'STUB'
#!/usr/bin/env bash
printf 'redis-cli %s\n' "$*" >> "$STUB_CALLS"
printf 'redis output\n'
STUB
make_stub "$tmp/bin/ss" <<'STUB'
#!/usr/bin/env bash
printf 'ss %s\n' "$*" >> "$STUB_CALLS"
printf 'socket stats\n'
STUB
make_stub "$tmp/bin/conntrack" <<'STUB'
#!/usr/bin/env bash
printf 'conntrack %s\n' "$*" >> "$STUB_CALLS"
printf 'conntrack entry\n'
STUB

export DOCKER_BIN="$tmp/bin/docker"
export JOURNALCTL_BIN="$tmp/bin/journalctl"
export MYSQL_BIN="$tmp/bin/mysql"
export REDIS_CLI_BIN="$tmp/bin/redis-cli"
export SS_BIN="$tmp/bin/ss"
export CONNTRACK_BIN="$tmp/bin/conntrack"

bash "$OPS_DIR/manual-capture.sh" \
    --since "2026-12-09 10:00:00" \
    --until "2026-12-09 11:00:00" \
    >/dev/null 2>"$tmp/stderr"

pack="$(readlink -f "$INCIDENT_ROOT/latest")"

# 成功路径：每个采集域都有文件，且全部登记为 included。
for file in \
    host/system.txt host/journal-window.txt host/journal-boots.txt \
    host/kernel-previous-boot.log host/sar/sa09 \
    containers/ps.txt containers/hw-backend-inspect.json \
    containers/hw-backend.log containers/hw-admin.log \
    app/application.log app/log-files.txt app/window.txt \
    db/status.txt db/processlist.txt db/innodb-status.txt \
    cache/info.txt cache/clients.txt cache/slowlog.txt \
    network/ss-summary.txt network/ss-listen.txt network/ss-tcp.txt \
    network/conntrack.txt; do
    assert_file "$pack/$file"
done

# 成功路径不应把已采集的域误报为缺失。
for item in journal sar docker mysql redis app-logs; do
    if grep -q "^${item}:" "$pack/missing.txt"; then
        fail "unexpected missing item: $item"
    fi
done
assert_contains "$pack/MANIFEST.txt" "image_tags: hw-backend:test"
# 只发现真实存在的容器，不得把不存在的 hw-redis 误报为缺失。
assert_no_path "$pack/containers/hw-redis.log"
assert_not_contains "$pack/missing.txt" "container:hw-redis"

# 时间窗必须传给 journalctl 和 docker logs。
assert_contains "$STUB_CALLS" "journalctl --since 2026-12-09T10:00:00"
assert_contains "$STUB_CALLS" "--until 2026-12-09T11:00:00"
assert_contains "$STUB_CALLS" "docker logs --since 2026-12-09T10:00:00"
assert_contains "$STUB_CALLS" "--tail 50000 hw-backend"

# 人工取证只读：不得出现终止/删除容器的动作。
for verb in restart stop kill rm; do
    if grep -Eq "(^| )${verb}( |$)" "$STUB_CALLS"; then
        fail "manual capture must not call docker $verb"
    fi
done

echo "PASS: manual capture collects every source with read-only stubs"
