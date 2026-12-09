#!/usr/bin/env bash
# 人工取证与自动取证共用的只读采集器。
#
# 调用方必须先 source lib/incident-common.sh 与本文件，并设置 ENV_FILE 及各
# *_BIN 覆盖；采集器只写事故包内文件，不重启、不停止、不删除任何服务。
#
# 统一签名：<pack> <capture_fn> [...profile]
# capture_fn 的参数顺序与 incident_capture 相同；自动取证传入带 30 秒预算的
# 包装函数，人工取证直接传 incident_capture，避免两套采集逻辑各自漂移。

incident_capture_processlist() {
    local pack="$1" capture_fn="$2" mysql_bin="$3" db_pass="$4" status
    shift 4
    if MYSQL_PWD="$db_pass" "$capture_fn" "$pack" db/processlist.txt 20 \
        "$mysql_bin" "$@" -e "SHOW FULL PROCESSLIST;"; then
        incident_record_included "$pack" db/processlist.txt
    else
        status=$?
        incident_record_capture_failure "$pack" mysql-processlist \
            "SHOW FULL PROCESSLIST 失败" "$status"
    fi
}

# 从 .env 解析 MySQL 连接信息；密码不进入命令行参数。
incident_capture_db() {
    local pack="$1" capture_fn="$2" profile="${3:-full}"
    local mysql_bin="${MYSQL_BIN:-mysql}"
    local env_file="${ENV_FILE:-/opt/hardware-mall/.env}"
    local db_host db_port db_name db_user db_pass status
    local -a args

    db_host="${DB_HOST:-$(incident_env_value DB_HOST "$env_file")}"; db_host="${db_host:-127.0.0.1}"
    db_port="${DB_PORT:-$(incident_env_value DB_PORT "$env_file")}"; db_port="${db_port:-3306}"
    db_name="${DB_NAME:-$(incident_env_value DB_NAME "$env_file")}"; db_name="${db_name:-hardware_mall}"
    db_user="${DB_USERNAME:-$(incident_env_value DB_USERNAME "$env_file")}"; db_user="${db_user:-hardware_mall}"
    db_pass="${MYSQL_PWD:-${DB_PASSWORD:-$(incident_env_value DB_PASSWORD "$env_file")}}"

    if ! incident_have "$mysql_bin"; then
        incident_record_missing "$pack" mysql "mysql 客户端不可用（$mysql_bin）"
        return 0
    fi
    if [ -z "$db_pass" ]; then
        incident_record_missing "$pack" mysql "缺少 DB_PASSWORD / MYSQL_PWD"
        return 0
    fi

    args=(--protocol=TCP -h "$db_host" -P "$db_port" -u "$db_user" "$db_name")

    if [ "$profile" = "processlist" ]; then
        incident_capture_processlist "$pack" "$capture_fn" "$mysql_bin" \
            "$db_pass" "${args[@]}"
        return 0
    fi

    if MYSQL_PWD="$db_pass" "$capture_fn" "$pack" db/status.txt 30 \
        "$mysql_bin" "${args[@]}" -e \
        "SHOW GLOBAL STATUS; SHOW VARIABLES WHERE Variable_name IN ('version','max_connections','innodb_buffer_pool_size','log_bin','binlog_expire_logs_seconds');"; then
        incident_record_included "$pack" db/status.txt
    else
        status=$?
        incident_record_capture_failure "$pack" mysql "mysql 查询失败" "$status"
        return 0
    fi

    incident_capture_processlist "$pack" "$capture_fn" "$mysql_bin" \
        "$db_pass" "${args[@]}"
    if MYSQL_PWD="$db_pass" "$capture_fn" "$pack" db/innodb-status.txt 20 \
        "$mysql_bin" "${args[@]}" -e "SHOW ENGINE INNODB STATUS\\G"; then
        incident_record_included "$pack" db/innodb-status.txt
    else
        status=$?
        incident_record_capture_failure "$pack" mysql-innodb \
            "SHOW ENGINE INNODB STATUS 失败" "$status"
    fi

    local slow_log="${MYSQL_SLOW_LOG:-/var/log/mysql/slow.log}"
    if [ -r "$slow_log" ]; then
        if tail -n 5000 "$slow_log" > "$pack/db/slow-log.tail" 2>/dev/null \
            && [ -s "$pack/db/slow-log.tail" ]; then
            incident_record_included "$pack" db/slow-log.tail
        else
            incident_record_missing "$pack" mysql-slow-log \
                "慢查询日志复制失败或为空（$slow_log）"
        fi
    else
        incident_record_missing "$pack" mysql-slow-log "慢查询日志不可读（$slow_log）"
    fi
}

# Redis 密码只通过 REDISCLI_AUTH 传给子进程，不出现在进程参数里。
incident_capture_cache() {
    local pack="$1" capture_fn="$2" profile="${3:-full}"
    local redis_bin="${REDIS_CLI_BIN:-redis-cli}"
    local env_file="${ENV_FILE:-/opt/hardware-mall/.env}"
    local redis_host redis_port redis_pass status
    local -a args auth_env=()

    redis_host="${REDIS_HOST:-$(incident_env_value REDIS_HOST "$env_file")}"; redis_host="${redis_host:-127.0.0.1}"
    redis_port="${REDIS_PORT:-$(incident_env_value REDIS_PORT "$env_file")}"; redis_port="${redis_port:-6379}"
    redis_pass="${REDIS_PASSWORD:-$(incident_env_value REDIS_PASSWORD "$env_file")}"

    if ! incident_have "$redis_bin"; then
        incident_record_missing "$pack" redis "redis-cli 不可用（$redis_bin）"
        return 0
    fi

    args=(-h "$redis_host" -p "$redis_port")
    if [ -n "$redis_pass" ]; then
        auth_env=(env REDISCLI_AUTH="$redis_pass")
    fi

    if "$capture_fn" "$pack" cache/info.txt 20 \
        "${auth_env[@]}" "$redis_bin" "${args[@]}" INFO; then
        incident_record_included "$pack" cache/info.txt
    else
        status=$?
        incident_record_capture_failure "$pack" redis "redis-cli INFO 失败" "$status"
        return 0
    fi

    if [ "$profile" = "info" ]; then
        return 0
    fi

    if "$capture_fn" "$pack" cache/clients.txt 20 \
        "${auth_env[@]}" "$redis_bin" "${args[@]}" CLIENT LIST; then
        incident_record_included "$pack" cache/clients.txt
    else
        status=$?
        incident_record_capture_failure "$pack" redis-clients \
            "redis-cli CLIENT LIST 失败" "$status"
    fi
    if "$capture_fn" "$pack" cache/slowlog.txt 20 \
        "${auth_env[@]}" "$redis_bin" "${args[@]}" SLOWLOG GET 50; then
        incident_record_included "$pack" cache/slowlog.txt
    else
        status=$?
        incident_record_capture_failure "$pack" redis-slowlog \
            "redis-cli SLOWLOG GET 失败" "$status"
    fi
}

incident_capture_network() {
    local pack="$1" capture_fn="$2"
    local ss_bin="${SS_BIN:-ss}" ip_bin="${IP_BIN:-ip}"
    local conntrack_bin="${CONNTRACK_BIN:-conntrack}"
    local net_dev="${PROC_NET_DEV_FILE:-/proc/net/dev}"
    local status

    if incident_have "$ss_bin"; then
        if "$capture_fn" "$pack" network/ss-summary.txt 20 "$ss_bin" -s; then
            incident_record_included "$pack" network/ss-summary.txt
        else
            status=$?
            incident_record_capture_failure "$pack" ss-summary "ss -s 失败" "$status"
        fi
        if "$capture_fn" "$pack" network/ss-listen.txt 20 "$ss_bin" -ltnp; then
            incident_record_included "$pack" network/ss-listen.txt
        else
            status=$?
            incident_record_capture_failure "$pack" ss-listen "ss -ltnp 失败" "$status"
        fi
        if "$capture_fn" "$pack" network/ss-tcp.txt 20 "$ss_bin" -tan; then
            incident_record_included "$pack" network/ss-tcp.txt
        else
            status=$?
            incident_record_capture_failure "$pack" ss-tcp "ss -tan 失败" "$status"
        fi
    else
        incident_record_missing "$pack" ss "ss 不可用（$ss_bin）"
    fi

    if [ -r "$net_dev" ]; then
        if "$capture_fn" "$pack" network/proc-net-dev.txt 5 cat "$net_dev"; then
            incident_record_included "$pack" network/proc-net-dev.txt
        else
            status=$?
            incident_record_capture_failure "$pack" proc-net-dev \
                "$net_dev 读取失败" "$status"
        fi
    else
        incident_record_missing "$pack" proc-net-dev "$net_dev 不可读"
    fi
    if incident_have "$ip_bin"; then
        if "$capture_fn" "$pack" network/ip-link.txt 20 "$ip_bin" -s link; then
            incident_record_included "$pack" network/ip-link.txt
        else
            status=$?
            incident_record_capture_failure "$pack" ip-link "ip -s link 失败" "$status"
        fi
    else
        incident_record_missing "$pack" ip-link "ip 不可用（$ip_bin）"
    fi
    if incident_have "$conntrack_bin"; then
        if "$capture_fn" "$pack" network/conntrack.txt 20 "$conntrack_bin" -L; then
            incident_record_included "$pack" network/conntrack.txt
        else
            status=$?
            incident_record_capture_failure "$pack" conntrack "conntrack -L 失败" "$status"
        fi
    else
        incident_record_missing "$pack" conntrack "conntrack 不可用（$conntrack_bin）"
    fi
}

incident_resolve_app_log_dir() {
    local docker_bin="${DOCKER_BIN:-docker}"
    local container="${APP_LOG_CONTAINER:-hw-backend}"
    local mount_dir="${APP_LOG_CONTAINER_DIR:-/var/log/hardware-mall}"
    local source

    if [ -n "${APP_LOG_DIR:-}" ]; then
        printf '%s\n' "$APP_LOG_DIR"
        return 0
    fi
    if incident_have "$docker_bin"; then
        source="$("$docker_bin" inspect -f \
            "{{range .Mounts}}{{if eq .Destination \"$mount_dir\"}}{{.Source}}{{end}}{{end}}" \
            "$container" 2>/dev/null || true)"
        if [ -n "$source" ]; then
            printf '%s\n' "$source"
            return 0
        fi
    fi
    return 1
}

# 自动包只记录应用日志元数据，不复制日志内容。
incident_capture_app_metadata() {
    local pack="$1" source
    source="$(incident_resolve_app_log_dir)" || source=""
    printf 'window_start: %s\nwindow_end: %s\nsource: %s\n' \
        "$window_start" "$window_end" "${source:-unresolved}" > "$pack/app/window.txt"
    incident_record_included "$pack" app/window.txt

    if [ -z "$source" ] || [ ! -d "$source" ]; then
        incident_record_missing "$pack" app-logs \
            "应用日志目录不可用（${source:-未解析到 docker 卷}）"
        return 0
    fi

    local fs_limit="${INCIDENT_FS_TIMEOUT:-0}"
    printf 'file\tsize\tmtime\tcopied\n' > "$pack/app/log-files.txt"
    if [ "$fs_limit" -le 0 ]; then
        incident_record_missing "$pack" app-logs \
            "取证耗时预算已耗尽，未列出应用日志元数据（$source）"
        return 0
    fi
    {
        if incident_have timeout; then
            timeout "$fs_limit" find "$source" -maxdepth 1 -type f \
                \( -name 'application.log' -o -name 'application.*' \) \
                -printf '%f\t%s\t%T@\n' 2>/dev/null || true
        else
            find "$source" -maxdepth 1 -type f \
                \( -name 'application.log' -o -name 'application.*' \) \
                -printf '%f\t%s\t%T@\n' 2>/dev/null || true
        fi
    } | sort -t $'\t' -k3,3nr \
        | awk -F '\t' '{ printf "%s\t%s\t%s\tno (auto 包只记录元数据)\n", $1, $2, $3 }' \
        >> "$pack/app/log-files.txt"
    incident_record_included "$pack" app/log-files.txt
    if [ "$(wc -l < "$pack/app/log-files.txt")" -le 1 ]; then
        incident_record_missing "$pack" app-logs \
            "目录内没有 application.log 或轮转文件（$source）"
    fi
}
