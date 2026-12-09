#!/usr/bin/env bash
# 人工事故取证：一条命令创建 canonical manual 包。
#
# 用法:
#   sudo bash manual-capture.sh [--since TIME] [--until TIME]
#
# 默认时间窗为最近 60 分钟。TIME 接受 date(1) 可解析的绝对时间或相对时间。
# 环境变量:
#   INCIDENT_ROOT         证据根目录，默认 /var/log/hardware-mall/incidents
#   INCIDENT_SINCE        等价于 --since
#   INCIDENT_UNTIL        等价于 --until
#   APP_LOG_DIR           应用日志目录；默认从 hw-backend 的 /var/log/hardware-mall 卷解析
#   APP_LOG_MAX_BYTES     应用日志导出上限，默认 209715200 (200MB)
#   CONTAINERS            要采集的容器名（空格分隔）；默认自动发现全部容器
#   MYSQL_BIN / REDIS_CLI_BIN / DOCKER_BIN / JOURNALCTL_BIN / SS_BIN / IP_BIN / CONNTRACK_BIN
#                         外部命令路径，供测试与非常规安装覆盖
#   SAR_DIR               sar 原始文件目录，默认依次尝试 /var/log/sysstat、/var/log/sa
#   ENV_FILE              默认 /opt/hardware-mall/.env
#
# 只读采集：不重启、不停止、不删除任何容器或主机服务。不接入 CI。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/incident-common.sh
. "$SCRIPT_DIR/lib/incident-common.sh"

ROLE="manual"
APP_LOG_MAX_BYTES="${APP_LOG_MAX_BYTES:-$INCIDENT_APP_LOG_MAX_BYTES}"
ENV_FILE="${ENV_FILE:-/opt/hardware-mall/.env}"
CONTAINERS="${CONTAINERS:-}"
APP_LOG_CONTAINER="${APP_LOG_CONTAINER:-hw-backend}"
APP_LOG_CONTAINER_DIR="${APP_LOG_CONTAINER_DIR:-/var/log/hardware-mall}"

DOCKER_BIN="${DOCKER_BIN:-docker}"
JOURNALCTL_BIN="${JOURNALCTL_BIN:-journalctl}"
MYSQL_BIN="${MYSQL_BIN:-mysql}"
REDIS_CLI_BIN="${REDIS_CLI_BIN:-redis-cli}"
SS_BIN="${SS_BIN:-ss}"
IP_BIN="${IP_BIN:-ip}"
CONNTRACK_BIN="${CONNTRACK_BIN:-conntrack}"

usage() {
    cat <<'EOF'
用法: sudo bash manual-capture.sh [--since TIME] [--until TIME]

默认时间窗为最近 60 分钟。TIME 接受 date(1) 可解析的绝对或相对时间。
环境变量: INCIDENT_ROOT, INCIDENT_SINCE, INCIDENT_UNTIL, APP_LOG_DIR,
APP_LOG_MAX_BYTES, CONTAINERS, ENV_FILE, SAR_DIR 以及各 *_BIN 命令覆盖。
只读采集：不重启、不停止、不删除任何容器或主机服务。
EOF
}

pack=""
finalized=0
finalize_on_exit() {
    local rc=$?
    trap - EXIT
    if [ "$finalized" -eq 0 ] && [ -n "$pack" ] && [ -d "$pack" ]; then
        # 采集被中断时也留下可读的 MANIFEST，而不是半成品目录。
        incident_finalize_pack "$pack" >/dev/null 2>&1 || true
    fi
    exit "$rc"
}
trap finalize_on_exit EXIT

# env_value <KEY> [file] — 从不 source .env，避免执行任意内容。
env_value() {
    local key="$1" file="${2:-$ENV_FILE}"
    [ -r "$file" ] || return 0
    sed -n "s/^${key}=//p" "$file" | tail -1 | sed 's/^"//; s/"$//; s/^'\''//; s/'\''$//'
}

capture_host_snapshot() {
    local pack="$1"
    local out="$pack/host/system.txt"
    {
        printf 'collected_at: '; date -Is
        printf 'uptime: '; uptime
        printf '\n--- uname ---\n'; uname -a
        printf '\n--- loadavg ---\n'; cat /proc/loadavg
        printf '\n--- free ---\n'; free -h
        printf '\n--- df ---\n'; df -h
        printf '\n--- df inode ---\n'; df -i
        printf '\n--- vmstat ---\n'; vmstat 1 3
        printf '\n--- pressure ---\n'
        for p in /proc/pressure/cpu /proc/pressure/io /proc/pressure/memory; do
            [ -r "$p" ] && { printf '%s:\n' "$p"; cat "$p"; }
        done
        printf '\n--- top rss ---\n'; ps -eo pid,ppid,rss,pcpu,comm --sort=-rss | head -20
    } > "$out" 2>&1 || true
    if [ -s "$out" ]; then
        incident_record_included "$pack" host/system.txt
    else
        incident_record_missing "$pack" host-system "系统快照为空"
    fi
}

capture_host() {
    local pack="$1" journal_bin="$JOURNALCTL_BIN" sar_dir status
    capture_host_snapshot "$pack"

    if ! incident_have "$journal_bin"; then
        incident_record_missing "$pack" journal "journalctl 不可用（$journal_bin）"
    else
        if incident_capture "$pack" host/journal-window.txt 60 \
            "$journal_bin" --since "$window_start" --until "$window_end" \
            --no-pager --output=short-iso; then
            incident_record_included "$pack" host/journal-window.txt
        else
            status=$?
            incident_record_missing "$pack" journal "journalctl 采集失败（退出码 $status）"
        fi
        if incident_capture "$pack" host/journal-boots.txt 20 \
            "$journal_bin" --list-boots --no-pager; then
            incident_record_included "$pack" host/journal-boots.txt
        else
            incident_record_missing "$pack" journal-boots \
                "journalctl --list-boots 失败（退出码 $?）"
        fi
        if incident_capture "$pack" host/kernel-previous-boot.log 30 \
            "$journal_bin" -k -b -1 --no-pager; then
            incident_record_included "$pack" host/kernel-previous-boot.log
        else
            incident_record_missing "$pack" kernel-previous-boot \
                "没有上一轮内核日志或读取失败（退出码 $?）"
        fi
    fi

    if incident_capture "$pack" host/cron.txt 15 sh -c \
        'crontab -l 2>&1 || true; printf "\n--- /etc/cron.d ---\n"; ls -l /etc/cron.d 2>&1 || true'; then
        incident_record_included "$pack" host/cron.txt
    else
        incident_record_missing "$pack" cron "crontab / /etc/cron.d 采集失败（退出码 $?）"
    fi

    if [ -n "${SAR_DIR:-}" ]; then
        sar_dir="$SAR_DIR"
    elif [ -d /var/log/sysstat ]; then
        sar_dir=/var/log/sysstat
    else
        sar_dir=/var/log/sa
    fi
    if [ ! -d "$sar_dir" ]; then
        incident_record_missing "$pack" sar "未找到 sar 原始文件目录（$sar_dir）"
    else
        mkdir -p "$pack/host/sar"
        local copied=0 file base
        while IFS= read -r -d '' file; do
            base="$(basename "$file")"
            if cp -a "$file" "$pack/host/sar/$base" 2>/dev/null; then
                incident_record_included "$pack" "host/sar/$base"
                copied=$((copied + 1))
            fi
        done < <(find "$sar_dir" -maxdepth 1 -type f \
            \( -name 'sa[0-9]*' -o -name 'sar[0-9]*' \) -print0 2>/dev/null)
        if [ "$copied" -eq 0 ]; then
            incident_record_missing "$pack" sar "sar 目录存在但没有原始数据文件（$sar_dir）"
        fi
    fi
}

capture_containers() {
    local pack="$1" docker_bin="$DOCKER_BIN" status container container_list
    if ! incident_have "$docker_bin"; then
        incident_record_missing "$pack" docker "docker CLI 不可用（$docker_bin）"
        return 0
    fi

    if incident_capture "$pack" containers/ps.txt 20 \
        "$docker_bin" ps -a --no-trunc --format \
        'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'; then
        incident_record_included "$pack" containers/ps.txt
    else
        status=$?
        incident_record_missing "$pack" docker "docker ps 失败（退出码 $status）"
        return 0
    fi

    if incident_capture "$pack" containers/stats.txt 20 "$docker_bin" stats --no-stream; then
        incident_record_included "$pack" containers/stats.txt
    else
        incident_record_missing "$pack" docker-stats "docker stats 失败（退出码 $?）"
    fi

    # 默认自动发现当前存在的容器，避免把不存在的容器误报为缺失。
    container_list="$(discover_containers "$docker_bin")"
    if [ -z "$container_list" ]; then
        incident_record_missing "$pack" containers "没有发现可采集的容器"
        return 0
    fi

    for container in $container_list; do
        if incident_capture "$pack" "containers/$container-inspect.json" 20 \
            "$docker_bin" inspect "$container"; then
            incident_record_included "$pack" "containers/$container-inspect.json"
        else
            status=$?
            incident_record_missing "$pack" "container:$container" \
                "docker inspect 失败（退出码 $status）"
            continue
        fi
        if incident_capture "$pack" "containers/$container.log" 30 \
            "$docker_bin" logs --since "$window_start" --until "$window_end" \
            --tail 50000 "$container"; then
            incident_record_included "$pack" "containers/$container.log"
        else
            status=$?
            incident_record_missing "$pack" "container-log:$container" \
                "docker logs 失败（退出码 $status）"
        fi
    done
}

resolve_app_log_dir() {
    local docker_bin="$DOCKER_BIN" source
    if [ -n "${APP_LOG_DIR:-}" ]; then
        printf '%s\n' "$APP_LOG_DIR"
        return 0
    fi
    if incident_have "$docker_bin"; then
        source="$("$docker_bin" inspect -f \
            "{{range .Mounts}}{{if eq .Destination \"$APP_LOG_CONTAINER_DIR\"}}{{.Source}}{{end}}{{end}}" \
            "$APP_LOG_CONTAINER" 2>/dev/null || true)"
        if [ -n "$source" ]; then
            printf '%s\n' "$source"
            return 0
        fi
    fi
    return 1
}

# 默认自动发现当前存在的容器；CONTAINERS 显式设置时以设置为准。
discover_containers() {
    local docker_bin="$1" list="${CONTAINERS:-}"
    if [ -z "$list" ] && incident_have "$docker_bin"; then
        list="$("$docker_bin" ps -a --format '{{.Names}}' 2>/dev/null || true)"
    fi
    printf '%s\n' "$list"
}

resolve_image_tags() {
    local tags="${IMAGE_TAGS:-}" docker_bin="$DOCKER_BIN" container image
    if [ -z "$tags" ] && incident_have "$docker_bin"; then
        for container in $(discover_containers "$docker_bin"); do
            image="$("$docker_bin" inspect -f '{{.Config.Image}}' "$container" 2>/dev/null || true)"
            [ -n "$image" ] || continue
            tags="${tags:+$tags,}$image"
        done
    fi
    printf '%s\n' "${tags:-unknown}"
}

capture_app_logs() {
    local pack="$1" source name mtime size remaining copied truncated total_files=0
    local max_bytes="$APP_LOG_MAX_BYTES"

    case "$max_bytes" in
        ''|*[!0-9]*) max_bytes="$INCIDENT_APP_LOG_MAX_BYTES" ;;
    esac

    source="$(resolve_app_log_dir)" || source=""
    if [ -z "$source" ] || [ ! -d "$source" ]; then
        incident_record_missing "$pack" app-logs \
            "应用日志目录不可用（${source:-未解析到 docker 卷}）"
        printf 'window_start: %s\nwindow_end: %s\nsource: %s\n' \
            "$window_start" "$window_end" "${source:-unresolved}" > "$pack/app/window.txt"
        return 0
    fi

    printf 'window_start: %s\nwindow_end: %s\nsource: %s\nmax_bytes: %s\n' \
        "$window_start" "$window_end" "$source" "$max_bytes" > "$pack/app/window.txt"
    incident_record_included "$pack" app/window.txt

    printf 'file\tsize\tmtime\ttruncated\n' > "$pack/app/log-files.txt"
    copied=0
    while IFS=$'\t' read -r mtime size name; do
        [ -n "$name" ] || continue
        # 当前 application.log 始终保留；轮转文件只保留窗口前后各 1 小时内的。
        if [ "$name" != "application.log" ]; then
            local mtime_epoch="${mtime%.*}"
            if [ "$mtime_epoch" -lt $((since_epoch - 3600)) ] \
                || [ "$mtime_epoch" -gt $((until_epoch + 3600)) ]; then
                continue
            fi
        fi
        total_files=$((total_files + 1))
        remaining=$((max_bytes - copied))
        if [ "$remaining" -le 0 ]; then
            truncated="skipped: 已达 ${max_bytes} 字节上限"
            printf '%s\t%s\t%s\t%s\n' "$name" "$size" "$mtime" "$truncated" >> "$pack/app/log-files.txt"
            incident_record_truncated "$pack" "app/$name" "未复制：已达 ${max_bytes} 字节上限"
            continue
        fi
        if [ "$size" -le "$remaining" ]; then
            cp -p "$source/$name" "$pack/app/$name"
            truncated="no"
            copied=$((copied + size))
        else
            tail -c "$remaining" "$source/$name" > "$pack/app/$name"
            local gzip_note=""
            case "$name" in
                *.gz) gzip_note="；gzip 尾部不可解压" ;;
            esac
            truncated="yes: 原 ${size} 字节，保留尾部 ${remaining} 字节${gzip_note}"
            copied=$((copied + remaining))
            incident_record_truncated "$pack" "app/$name" \
                "原 ${size} 字节，保留尾部 ${remaining} 字节（上限 ${max_bytes}）${gzip_note}"
        fi
        printf '%s\t%s\t%s\t%s\n' "$name" "$size" "$mtime" "$truncated" >> "$pack/app/log-files.txt"
        incident_record_included "$pack" "app/$name"
    done < <(find "$source" -maxdepth 1 -type f \
        \( -name 'application.log' -o -name 'application.*' \) \
        -printf '%T@\t%s\t%f\n' 2>/dev/null | sort -t $'\t' -k1,1nr)

    incident_record_included "$pack" app/log-files.txt
    if [ "$total_files" -eq 0 ]; then
        incident_record_missing "$pack" app-logs "目录内没有 application.log 或轮转文件（$source）"
    fi
}

capture_db() {
    local pack="$1" status
    local mysql_bin="$MYSQL_BIN"
    local db_host db_port db_name db_user db_pass
    db_host="${DB_HOST:-$(env_value DB_HOST)}"; db_host="${db_host:-127.0.0.1}"
    db_port="${DB_PORT:-$(env_value DB_PORT)}"; db_port="${db_port:-3306}"
    db_name="${DB_NAME:-$(env_value DB_NAME)}"; db_name="${db_name:-hardware_mall}"
    db_user="${DB_USERNAME:-$(env_value DB_USERNAME)}"; db_user="${db_user:-hardware_mall}"
    db_pass="${MYSQL_PWD:-${DB_PASSWORD:-$(env_value DB_PASSWORD)}}"

    if ! incident_have "$mysql_bin"; then
        incident_record_missing "$pack" mysql "mysql 客户端不可用（$mysql_bin）"
        return 0
    fi
    if [ -z "$db_pass" ]; then
        incident_record_missing "$pack" mysql "缺少 DB_PASSWORD / MYSQL_PWD"
        return 0
    fi

    local -a args=(--protocol=TCP -h "$db_host" -P "$db_port" -u "$db_user" "$db_name")
    if MYSQL_PWD="$db_pass" incident_capture "$pack" db/status.txt 30 \
        "$mysql_bin" "${args[@]}" -e \
        "SHOW GLOBAL STATUS; SHOW VARIABLES WHERE Variable_name IN ('version','max_connections','innodb_buffer_pool_size','log_bin','binlog_expire_logs_seconds');"; then
        incident_record_included "$pack" db/status.txt
    else
        status=$?
        incident_record_missing "$pack" mysql "mysql 查询失败（退出码 $status）"
        return 0
    fi

    if MYSQL_PWD="$db_pass" incident_capture "$pack" db/processlist.txt 20 \
        "$mysql_bin" "${args[@]}" -e "SHOW FULL PROCESSLIST;"; then
        incident_record_included "$pack" db/processlist.txt
    else
        incident_record_missing "$pack" mysql-processlist "SHOW FULL PROCESSLIST 失败（退出码 $?）"
    fi
    if MYSQL_PWD="$db_pass" incident_capture "$pack" db/innodb-status.txt 20 \
        "$mysql_bin" "${args[@]}" -e "SHOW ENGINE INNODB STATUS\\G"; then
        incident_record_included "$pack" db/innodb-status.txt
    else
        incident_record_missing "$pack" mysql-innodb "SHOW ENGINE INNODB STATUS 失败（退出码 $?）"
    fi

    local slow_log="${MYSQL_SLOW_LOG:-/var/log/mysql/slow.log}"
    if [ -r "$slow_log" ]; then
        if tail -n 5000 "$slow_log" > "$pack/db/slow-log.tail" 2>/dev/null \
            && [ -s "$pack/db/slow-log.tail" ]; then
            incident_record_included "$pack" db/slow-log.tail
        else
            incident_record_missing "$pack" mysql-slow-log "慢查询日志复制失败或为空（$slow_log）"
        fi
    else
        incident_record_missing "$pack" mysql-slow-log "慢查询日志不可读（$slow_log）"
    fi
}

capture_cache() {
    local pack="$1" status
    local redis_bin="$REDIS_CLI_BIN"
    local redis_host redis_port redis_pass
    redis_host="${REDIS_HOST:-$(env_value REDIS_HOST)}"; redis_host="${redis_host:-127.0.0.1}"
    redis_port="${REDIS_PORT:-$(env_value REDIS_PORT)}"; redis_port="${redis_port:-6379}"
    redis_pass="${REDIS_PASSWORD:-$(env_value REDIS_PASSWORD)}"

    if ! incident_have "$redis_bin"; then
        incident_record_missing "$pack" redis "redis-cli 不可用（$redis_bin）"
        return 0
    fi

    local -a args=(-h "$redis_host" -p "$redis_port")
    local -a auth_env=()
    if [ -n "$redis_pass" ]; then
        # 用 REDISCLI_AUTH 避免密码出现在进程参数；只在本次命令环境内生效。
        auth_env=(env REDISCLI_AUTH="$redis_pass")
    fi

    if incident_capture "$pack" cache/info.txt 20 \
        "${auth_env[@]}" "$redis_bin" "${args[@]}" INFO; then
        incident_record_included "$pack" cache/info.txt
    else
        status=$?
        incident_record_missing "$pack" redis "redis-cli INFO 失败（退出码 $status）"
        return 0
    fi
    if incident_capture "$pack" cache/clients.txt 20 \
        "${auth_env[@]}" "$redis_bin" "${args[@]}" CLIENT LIST; then
        incident_record_included "$pack" cache/clients.txt
    else
        incident_record_missing "$pack" redis-clients "redis-cli CLIENT LIST 失败（退出码 $?）"
    fi
    if incident_capture "$pack" cache/slowlog.txt 20 \
        "${auth_env[@]}" "$redis_bin" "${args[@]}" SLOWLOG GET 50; then
        incident_record_included "$pack" cache/slowlog.txt
    else
        incident_record_missing "$pack" redis-slowlog "redis-cli SLOWLOG GET 失败（退出码 $?）"
    fi
}

capture_network() {
    local pack="$1" ss_bin="$SS_BIN" ip_bin="$IP_BIN" status
    if incident_have "$ss_bin"; then
        if incident_capture "$pack" network/ss-summary.txt 20 "$ss_bin" -s; then
            incident_record_included "$pack" network/ss-summary.txt
        else
            incident_record_missing "$pack" ss-summary "ss -s 失败（退出码 $?）"
        fi
        if incident_capture "$pack" network/ss-listen.txt 20 "$ss_bin" -ltnp; then
            incident_record_included "$pack" network/ss-listen.txt
        else
            incident_record_missing "$pack" ss-listen "ss -ltnp 失败（退出码 $?）"
        fi
        if incident_capture "$pack" network/ss-tcp.txt 20 "$ss_bin" -tan; then
            incident_record_included "$pack" network/ss-tcp.txt
        else
            incident_record_missing "$pack" ss-tcp "ss -tan 失败（退出码 $?）"
        fi
    else
        incident_record_missing "$pack" ss "ss 不可用（$ss_bin）"
    fi

    if [ -r /proc/net/dev ]; then
        if cp /proc/net/dev "$pack/network/proc-net-dev.txt"; then
            incident_record_included "$pack" network/proc-net-dev.txt
        else
            incident_record_missing "$pack" proc-net-dev "/proc/net/dev 复制失败"
        fi
    else
        incident_record_missing "$pack" proc-net-dev "/proc/net/dev 不可读"
    fi
    if incident_have "$ip_bin"; then
        if incident_capture "$pack" network/ip-link.txt 20 "$ip_bin" -s link; then
            incident_record_included "$pack" network/ip-link.txt
        else
            incident_record_missing "$pack" ip-link "ip -s link 失败（退出码 $?）"
        fi
    else
        incident_record_missing "$pack" ip-link "ip 不可用（$ip_bin）"
    fi
    if incident_have "$CONNTRACK_BIN"; then
        if incident_capture "$pack" network/conntrack.txt 20 "$CONNTRACK_BIN" -L; then
            incident_record_included "$pack" network/conntrack.txt
        else
            status=$?
            incident_record_missing "$pack" conntrack "conntrack -L 失败（退出码 $status）"
        fi
    else
        incident_record_missing "$pack" conntrack "conntrack 不可用（$CONNTRACK_BIN）"
    fi
}

since_arg="${INCIDENT_SINCE:-}"
until_arg="${INCIDENT_UNTIL:-}"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --since)
            [ "$#" -ge 2 ] || incident_die "--since requires a value"
            since_arg="$2"
            shift 2
            ;;
        --until)
            [ "$#" -ge 2 ] || incident_die "--until requires a value"
            until_arg="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            incident_die "unknown argument: $1"
            ;;
    esac
done

now_epoch="$(date +%s)"
if [ -n "$since_arg" ]; then
    since_epoch="$(incident_parse_time "$since_arg")" \
        || incident_die "invalid --since: $since_arg"
else
    since_epoch=$((now_epoch - 3600))
fi
if [ -n "$until_arg" ]; then
    until_epoch="$(incident_parse_time "$until_arg")" \
        || incident_die "invalid --until: $until_arg"
else
    until_epoch="$now_epoch"
fi
if [ "$since_epoch" -gt "$until_epoch" ]; then
    incident_die "--since must not be later than --until"
fi

window_start="$(incident_epoch_to_iso "$since_epoch")"
window_end="$(incident_epoch_to_iso "$until_epoch")"
window="$window_start ~ $window_end"

pack="$(incident_new_pack "$ROLE")"
incident_id="$(basename "$pack")"

collector_path="$SCRIPT_DIR/manual-capture.sh"
collector_sha256="$(incident_sha256_combined "$collector_path" "$SCRIPT_DIR/lib/incident-common.sh")"
detected_at="${DETECTED_AT:-$window_end}"
release_tag="${RELEASE_TAG:-unknown}"
if [ "$release_tag" = "unknown" ] && [ -r /opt/hardware-mall/.current-image-tag ]; then
    release_tag="$(< /opt/hardware-mall/.current-image-tag)"
fi
image_tags="$(resolve_image_tags)"

incident_manifest_set "$pack" incident_id "$incident_id"
incident_manifest_set "$pack" trigger "$ROLE"
incident_manifest_set "$pack" detected_at "$detected_at"
incident_manifest_set "$pack" window_start "$window_start"
incident_manifest_set "$pack" window_end "$window_end"
incident_manifest_set "$pack" window "$window"
incident_manifest_set "$pack" hostname "$(hostname 2>/dev/null || printf unknown)"
incident_manifest_set "$pack" kernel "$(uname -r 2>/dev/null || printf unknown)"
incident_manifest_set "$pack" release_tag "$release_tag"
incident_manifest_set "$pack" image_tags "$image_tags"
incident_manifest_set "$pack" collector_role "ops/manual-capture.sh"
incident_manifest_set "$pack" collector_path "$collector_path"
incident_manifest_set "$pack" collector_sha256 "$collector_sha256"
incident_manifest_set "$pack" sensitive_warning "$INCIDENT_SENSITIVE_WARNING"

capture_host "$pack"
capture_containers "$pack"
capture_app_logs "$pack"
capture_db "$pack"
capture_cache "$pack"
capture_network "$pack"

incident_finalize_pack "$pack"
finalized=1

printf '%s\n' "$pack"
incident_log "manual evidence pack written: $pack"
