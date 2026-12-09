#!/usr/bin/env bash
# 自动事故取证：由 root cron 每分钟调用，按五类信号决定是否留证据。
#
# 用法:
#   sudo bash auto-capture.sh
#
# 触发类别：health（健康检查连续失败）、cpu（/proc/stat 使用率）、
# load（load1 / 核数）、psi（/proc/pressure io 或 cpu）、disk（磁盘读取速率）。
# 每类各自维护连续计数与冷却；任一达到阈值时生成一个 <YYYYMMDD-HHMMSS>-auto/
# 事故包，MANIFEST 的 trigger 记录触发源（多类同时命中时以逗号分隔）。
#
# 纪律：只读采集，不重启、不停止、不删除容器；唯一的信号操作是向 JVM 发送
# SIGQUIT 获取线程栈（JVM 不会因此退出）。容器不在运行（发布窗口）时直接退出，
# 不计失败、不写状态、不生成包。
#
# 环境变量（全部可覆盖）:
#   INCIDENT_ROOT            证据根目录，默认 /var/log/hardware-mall/incidents
#   STATE_DIR                触发计数与冷却状态，默认 /var/lib/hardware-mall/watchdog
#   CONTAINER                被监控容器，默认 hw-backend
#   HEALTH_URL / HEALTH_TIMEOUT / HEALTH_FAIL_THRESHOLD
#   CPU_THRESHOLD / CPU_SUSTAIN_MIN
#   LOAD_MULTIPLIER / LOAD_SUSTAIN_MIN / CPU_CORES
#   PSI_IO_THRESHOLD / PSI_CPU_THRESHOLD / PSI_SUSTAIN_MIN
#   DISK_READ_THRESHOLD_MB / DISK_READ_SUSTAIN_MIN
#   COOLDOWN_MIN             每类触发后的冷却分钟数，默认 30
#   INCIDENT_CAPTURE_FORCE=1 绕过阈值与冷却，用于演练和测试
#   CAPTURE_BUDGET_SECONDS   单次取证目标耗时，默认 30 秒
#   THREADDUMP_WAIT_SECONDS  SIGQUIT 后等待线程栈写入日志的秒数，默认 3
#   *_BIN / *_FILE           外部命令与指标文件覆盖，供测试使用
#
# 不接入 CI。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/incident-common.sh
. "$SCRIPT_DIR/lib/incident-common.sh"

ROLE="auto"
TRIGGERS=(health cpu load psi disk)

CONTAINER="${CONTAINER:-hw-backend}"
STATE_DIR="${STATE_DIR:-/var/lib/hardware-mall/watchdog}"
ENV_FILE="${ENV_FILE:-/opt/hardware-mall/.env}"
APP_LOG_DIR="${APP_LOG_DIR:-}"
APP_LOG_CONTAINER="${APP_LOG_CONTAINER:-hw-backend}"
APP_LOG_CONTAINER_DIR="${APP_LOG_CONTAINER_DIR:-/var/log/hardware-mall}"

DOCKER_BIN="${DOCKER_BIN:-docker}"
CURL_BIN="${CURL_BIN:-curl}"
MYSQL_BIN="${MYSQL_BIN:-mysql}"
REDIS_CLI_BIN="${REDIS_CLI_BIN:-redis-cli}"
SS_BIN="${SS_BIN:-ss}"
CONNTRACK_BIN="${CONNTRACK_BIN:-conntrack}"

LOADAVG_FILE="${LOADAVG_FILE:-/proc/loadavg}"
PROC_STAT_FILE="${PROC_STAT_FILE:-/proc/stat}"
PRESSURE_CPU_FILE="${PRESSURE_CPU_FILE:-/proc/pressure/cpu}"
PRESSURE_IO_FILE="${PRESSURE_IO_FILE:-/proc/pressure/io}"
DISKSTATS_FILE="${DISKSTATS_FILE:-/proc/diskstats}"
SYS_BLOCK_DIR="${SYS_BLOCK_DIR:-/sys/block}"
PROC_NET_DEV_FILE="${PROC_NET_DEV_FILE:-/proc/net/dev}"

HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:8080/actuator/health}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-5}"
HEALTH_FAIL_THRESHOLD="${HEALTH_FAIL_THRESHOLD:-2}"
CPU_THRESHOLD="${CPU_THRESHOLD:-50}"
CPU_SUSTAIN_MIN="${CPU_SUSTAIN_MIN:-3}"
LOAD_MULTIPLIER="${LOAD_MULTIPLIER:-2}"
LOAD_SUSTAIN_MIN="${LOAD_SUSTAIN_MIN:-3}"
PSI_IO_THRESHOLD="${PSI_IO_THRESHOLD:-20}"
PSI_CPU_THRESHOLD="${PSI_CPU_THRESHOLD:-20}"
PSI_SUSTAIN_MIN="${PSI_SUSTAIN_MIN:-2}"
DISK_READ_THRESHOLD_MB="${DISK_READ_THRESHOLD_MB:-20}"
DISK_READ_SUSTAIN_MIN="${DISK_READ_SUSTAIN_MIN:-5}"
COOLDOWN_MIN="${COOLDOWN_MIN:-30}"
CAPTURE_BUDGET_SECONDS="${CAPTURE_BUDGET_SECONDS:-30}"
THREADDUMP_WAIT_SECONDS="${THREADDUMP_WAIT_SECONDS:-3}"
INCIDENT_CAPTURE_FORCE="${INCIDENT_CAPTURE_FORCE:-0}"

usage() {
    cat <<'EOF'
用法: sudo bash auto-capture.sh

由 root cron 每分钟调用。健康检查连续失败、CPU 使用率、load1、PSI、
磁盘读取速率任一类达到阈值时生成 <YYYYMMDD-HHMMSS>-auto/ 事故包。
环境变量: INCIDENT_ROOT, STATE_DIR, CONTAINER, HEALTH_URL,
HEALTH_FAIL_THRESHOLD, CPU_THRESHOLD, CPU_SUSTAIN_MIN, LOAD_MULTIPLIER,
LOAD_SUSTAIN_MIN, PSI_IO_THRESHOLD, PSI_CPU_THRESHOLD, PSI_SUSTAIN_MIN,
DISK_READ_THRESHOLD_MB, DISK_READ_SUSTAIN_MIN, COOLDOWN_MIN,
CAPTURE_BUDGET_SECONDS, THREADDUMP_WAIT_SECONDS, INCIDENT_CAPTURE_FORCE。
只读采集：不重启、不停止、不删除任何容器或主机服务。
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) incident_die "unknown argument: $1" ;;
    esac
done

# 只在数字合法时采用覆盖值，避免 cron 里一个错别字把阈值变成 0。
uint_or() {
    case "${1-}" in
        ''|*[!0-9]*) printf '%s\n' "$2" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

HEALTH_FAIL_THRESHOLD="$(uint_or "$HEALTH_FAIL_THRESHOLD" 2)"
CPU_THRESHOLD="$(uint_or "$CPU_THRESHOLD" 50)"
CPU_SUSTAIN_MIN="$(uint_or "$CPU_SUSTAIN_MIN" 3)"
LOAD_SUSTAIN_MIN="$(uint_or "$LOAD_SUSTAIN_MIN" 3)"
PSI_IO_THRESHOLD="$(uint_or "$PSI_IO_THRESHOLD" 20)"
PSI_CPU_THRESHOLD="$(uint_or "$PSI_CPU_THRESHOLD" 20)"
PSI_SUSTAIN_MIN="$(uint_or "$PSI_SUSTAIN_MIN" 2)"
DISK_READ_THRESHOLD_MB="$(uint_or "$DISK_READ_THRESHOLD_MB" 20)"
DISK_READ_SUSTAIN_MIN="$(uint_or "$DISK_READ_SUSTAIN_MIN" 5)"
COOLDOWN_MIN="$(uint_or "$COOLDOWN_MIN" 30)"
CAPTURE_BUDGET_SECONDS="$(uint_or "$CAPTURE_BUDGET_SECONDS" 30)"
THREADDUMP_WAIT_SECONDS="$(uint_or "$THREADDUMP_WAIT_SECONDS" 3)"

if ! printf '%s' "$LOAD_MULTIPLIER" | grep -Eq '^[0-9]+([.][0-9]+)?$' \
    || ! awk -v m="$LOAD_MULTIPLIER" 'BEGIN{exit !(m + 0 > 0)}'; then
    LOAD_MULTIPLIER=2
fi

if [ -z "${CPU_CORES:-}" ]; then
    CPU_CORES="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    CPU_CORES="$(uint_or "$CPU_CORES" 1)"
    [ "$CPU_CORES" -ge 1 ] || CPU_CORES=1
else
    CPU_CORES="$(uint_or "$CPU_CORES" 1)"
    [ "$CPU_CORES" -ge 1 ] || CPU_CORES=1
fi

state_get() {
    local name="$1" fallback="${2-}"
    cat "$STATE_DIR/$name" 2>/dev/null || printf '%s\n' "$fallback"
}

state_put() {
    local name="$1" value="$2"
    printf '%s\n' "$value" > "$STATE_DIR/$name"
}

# ---- 五类指标采样：命中返回 0，未命中返回 1 ---------------------------------

sample_health() {
    incident_have "$CURL_BIN" || return 1
    if "$CURL_BIN" -fsS -m "$HEALTH_TIMEOUT" -o /dev/null "$HEALTH_URL" \
        >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

sample_cpu() {
    local now="$1" total idle prev pnow ptotal pidle elapsed dtotal didle usage
    read -r total idle < <(
        awk '/^cpu /{ idle = $5 + $6; total = 0; for (i = 2; i <= NF; i++) total += $i; print total, idle; exit }' \
            "$PROC_STAT_FILE" 2>/dev/null || true
    )
    [ -n "${total:-}" ] && [ -n "${idle:-}" ] || return 1

    prev="$(state_get cpu.prev)"
    if [ -z "$prev" ]; then
        state_put cpu.prev "$now $total $idle"
        return 1
    fi
    read -r pnow ptotal pidle <<<"$prev"
    [ -n "${pnow:-}" ] && [ -n "${ptotal:-}" ] && [ -n "${pidle:-}" ] || {
        state_put cpu.prev "$now $total $idle"
        return 1
    }

    state_put cpu.prev "$now $total $idle"
    # 计数器回退说明重启过，跳过本次差分。
    [ "$total" -ge "$ptotal" ] && [ "$idle" -ge "$pidle" ] || return 1

    elapsed=$((now - pnow))
    [ "$elapsed" -ge 1 ] || elapsed=1
    dtotal=$((total - ptotal))
    didle=$((idle - pidle))
    [ "$dtotal" -gt 0 ] || return 1
    usage=$(( (dtotal - didle) * 100 / dtotal ))
    [ "$usage" -gt "$CPU_THRESHOLD" ]
}

sample_load() {
    local load1 limit
    [ -r "$LOADAVG_FILE" ] || return 1
    load1="$(awk 'NR == 1{print $1; exit}' "$LOADAVG_FILE" 2>/dev/null || true)"
    [ -n "$load1" ] || return 1
    limit="$(awk -v c="$CPU_CORES" -v m="$LOAD_MULTIPLIER" 'BEGIN{printf "%.3f", c * m}')"
    awk -v l="$load1" -v t="$limit" 'BEGIN{exit !(l + 0 > t + 0)}'
}

psi_avg10() {
    awk '/^some /{
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^avg10=/) { sub(/^avg10=/, "", $i); print $i; exit }
        }
    }' "$1" 2>/dev/null || true
}

sample_psi() {
    local io cpu
    io="$(psi_avg10 "$PRESSURE_IO_FILE")"
    cpu="$(psi_avg10 "$PRESSURE_CPU_FILE")"
    if [ -n "$io" ] && awk -v v="$io" -v t="$PSI_IO_THRESHOLD" \
        'BEGIN{exit !(v + 0 > t + 0)}'; then
        return 0
    fi
    if [ -n "$cpu" ] && awk -v v="$cpu" -v t="$PSI_CPU_THRESHOLD" \
        'BEGIN{exit !(v + 0 > t + 0)}'; then
        return 0
    fi
    return 1
}

# 汇总整盘读取扇区；/sys/block 存在时忽略分区行，避免重复计数。
disk_sectors_read() {
    local devices=""
    if [ -d "$SYS_BLOCK_DIR" ]; then
        devices="$(ls "$SYS_BLOCK_DIR" 2>/dev/null | tr '\n' ' ' || true)"
    fi
    awk -v devs="$devices" '
        BEGIN {
            n = split(devs, a, " ")
            for (i = 1; i <= n; i++) if (a[i] != "") whole[a[i]] = 1
        }
        {
            if (n == 0 || ($3 in whole)) sectors += $6
        }
        END { printf "%.0f\n", sectors + 0 }
    ' "$DISKSTATS_FILE" 2>/dev/null || true
}

sample_disk() {
    local now="$1" sectors prev pnow psectors elapsed delta mibps
    [ -r "$DISKSTATS_FILE" ] || return 1
    sectors="$(disk_sectors_read)"
    [ -n "$sectors" ] || return 1

    prev="$(state_get disk.prev)"
    state_put disk.prev "$now $sectors"
    if [ -z "$prev" ]; then
        return 1
    fi
    read -r pnow psectors <<<"$prev"
    [ -n "${pnow:-}" ] && [ -n "${psectors:-}" ] || return 1
    [ "$sectors" -ge "$psectors" ] || return 1

    elapsed=$((now - pnow))
    [ "$elapsed" -ge 1 ] || elapsed=1
    delta=$((sectors - psectors))
    [ "$delta" -gt 0 ] || return 1
    mibps="$(awk -v d="$delta" -v e="$elapsed" \
        'BEGIN{printf "%.3f", (d * 512) / e / 1048576}')"
    awk -v v="$mibps" -v t="$DISK_READ_THRESHOLD_MB" \
        'BEGIN{exit !(v + 0 > t + 0)}'
}

required_count() {
    case "$1" in
        health) printf '%s\n' "$HEALTH_FAIL_THRESHOLD" ;;
        cpu) printf '%s\n' "$CPU_SUSTAIN_MIN" ;;
        load) printf '%s\n' "$LOAD_SUSTAIN_MIN" ;;
        psi) printf '%s\n' "$PSI_SUSTAIN_MIN" ;;
        disk) printf '%s\n' "$DISK_READ_SUSTAIN_MIN" ;;
    esac
}

window_seconds_for() {
    case "$1" in
        health) printf '%s\n' 60 ;;
        cpu) printf '%s\n' "$((CPU_SUSTAIN_MIN * 60))" ;;
        load) printf '%s\n' "$((LOAD_SUSTAIN_MIN * 60))" ;;
        psi) printf '%s\n' "$((PSI_SUSTAIN_MIN * 60))" ;;
        disk) printf '%s\n' "$((DISK_READ_SUSTAIN_MIN * 60))" ;;
    esac
}

# ---- 容器守卫 ---------------------------------------------------------------

if ! incident_have "$DOCKER_BIN"; then
    incident_log "docker CLI 不可用（$DOCKER_BIN），跳过本次检查"
    exit 0
fi

container_running="$("$DOCKER_BIN" inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)"
case "$container_running" in
    *true*) ;;
    *)
        # 发布窗口或已停止：不计失败、不写状态、不生成包。
        exit 0
        ;;
esac

(umask 077 && mkdir -p "$STATE_DIR") || incident_die "cannot create state dir: $STATE_DIR"
chmod 0700 "$STATE_DIR"

now_epoch="$(date +%s)"
fired=()
fired_window=60

if [ "$INCIDENT_CAPTURE_FORCE" = "1" ]; then
    fired=(force)
else
    for trigger in "${TRIGGERS[@]}"; do
        count="$(state_get "$trigger.count" 0)"
        count="$(uint_or "$count" 0)"
        if "sample_$trigger" "$now_epoch"; then
            count=$((count + 1))
        else
            count=0
        fi
        state_put "$trigger.count" "$count"

        [ "$count" -ge "$(required_count "$trigger")" ] || continue

        last="$(state_get "$trigger.last" 0)"
        last="$(uint_or "$last" 0)"
        if [ $((now_epoch - last)) -lt $((COOLDOWN_MIN * 60)) ]; then
            # 冷却期内不重复取证；计数归零，冷却结束后需要重新累计。
            state_put "$trigger.count" 0
            continue
        fi
        fired+=("$trigger")
        seconds="$(window_seconds_for "$trigger")"
        [ "$seconds" -le "$fired_window" ] || fired_window="$seconds"
    done
fi

if [ "${#fired[@]}" -eq 0 ]; then
    exit 0
fi

# 在采集前写入冷却时间，避免采集中途失败被 cron 每分钟重试放大故障。
for trigger in "${fired[@]}"; do
    [ "$trigger" = "force" ] && continue
    state_put "$trigger.last" "$now_epoch"
    state_put "$trigger.count" 0
done

trigger_value="auto:$(IFS=,; printf '%s' "${fired[*]}")"
window_start_epoch=$((now_epoch - fired_window))
[ "$window_start_epoch" -ge 0 ] || window_start_epoch=0
window_start="$(incident_epoch_to_iso "$window_start_epoch")"
window_end="$(incident_epoch_to_iso "$now_epoch")"
window="$window_start ~ $window_end"

pack=""
finalized=0
finalize_on_exit() {
    local rc=$?
    trap - EXIT
    if [ "$finalized" -eq 0 ] && [ -n "$pack" ] && [ -d "$pack" ]; then
        # 采集中断时也留下可读的 MANIFEST，而不是半成品目录。
        incident_finalize_pack "$pack" >/dev/null 2>&1 || true
    fi
    exit "$rc"
}
trap finalize_on_exit EXIT

pack="$(incident_new_pack "$ROLE")"
incident_id="$(basename "$pack")"

collector_path="$SCRIPT_DIR/auto-capture.sh"
collector_sha256="$(incident_sha256_combined "$collector_path" "$SCRIPT_DIR/lib/incident-common.sh")"
release_tag="${RELEASE_TAG:-unknown}"
if [ "$release_tag" = "unknown" ] && [ -r /opt/hardware-mall/.current-image-tag ]; then
    release_tag="$(< /opt/hardware-mall/.current-image-tag)"
fi
if [ -n "${IMAGE_TAGS:-}" ]; then
    image_tags="$IMAGE_TAGS"
else
    image_tags="$("$DOCKER_BIN" inspect -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true)"
    image_tags="${image_tags:-unknown}"
fi

incident_manifest_set "$pack" incident_id "$incident_id"
incident_manifest_set "$pack" trigger "$trigger_value"
incident_manifest_set "$pack" detected_at "$window_end"
incident_manifest_set "$pack" window_start "$window_start"
incident_manifest_set "$pack" window_end "$window_end"
incident_manifest_set "$pack" window "$window"
incident_manifest_set "$pack" hostname "$(hostname 2>/dev/null || printf unknown)"
incident_manifest_set "$pack" kernel "$(uname -r 2>/dev/null || printf unknown)"
incident_manifest_set "$pack" release_tag "$release_tag"
incident_manifest_set "$pack" image_tags "$image_tags"
incident_manifest_set "$pack" collector_role "ops/auto-capture.sh"
incident_manifest_set "$pack" collector_path "$collector_path"
incident_manifest_set "$pack" collector_sha256 "$collector_sha256"
incident_manifest_set "$pack" sensitive_warning "$INCIDENT_SENSITIVE_WARNING"

# ---- 采集：单次目标不超过 CAPTURE_BUDGET_SECONDS ---------------------------

capture_deadline=$(( $(date +%s) + CAPTURE_BUDGET_SECONDS ))

budget_remaining() {
    local remaining=$((capture_deadline - $(date +%s)))
    [ "$remaining" -ge 0 ] || remaining=0
    printf '%s\n' "$remaining"
}

# capture_within_budget <pack> <relative file> <command timeout> <command...>
capture_within_budget() {
    local pack_dir="$1" rel="$2" limit="$3" remaining
    shift 3
    remaining="$(budget_remaining)"
    if [ "$remaining" -le 0 ]; then
        incident_record_missing "$pack_dir" "$rel" \
            "取证耗时预算 ${CAPTURE_BUDGET_SECONDS}s 已耗尽"
        return 1
    fi
    [ "$limit" -le "$remaining" ] || limit="$remaining"
    incident_capture "$pack_dir" "$rel" "$limit" "$@"
}

capture_host_snapshot() {
    local pack_dir="$1" status
    if capture_within_budget "$pack_dir" host/system.txt 10 sh -c '
        printf "collected_at: "; date -Is
        printf "trigger: %s\n" "$1"
        printf "uptime: "; uptime
        printf "\n--- uname ---\n"; uname -a
        printf "\n--- loadavg ---\n"; cat "$2" 2>/dev/null || true
        printf "\n--- free ---\n"; free -h
        printf "\n--- df ---\n"; df -h
        printf "\n--- pressure ---\n"
        for pressure in "$3" "$4"; do
            [ -r "$pressure" ] && { printf "%s:\n" "$pressure"; cat "$pressure"; }
        done
        printf "\n--- top rss ---\n"; ps -eo pid,ppid,rss,pcpu,comm --sort=-rss | head -20
    ' sh "$trigger_value" "$LOADAVG_FILE" "$PRESSURE_CPU_FILE" "$PRESSURE_IO_FILE"; then
        incident_record_included "$pack_dir" host/system.txt
    else
        status=$?
        incident_record_missing "$pack_dir" host-system \
            "系统快照采集失败（退出码 $status）"
    fi
}

capture_containers() {
    local pack_dir="$1" status
    if capture_within_budget "$pack_dir" containers/ps.txt 10 \
        "$DOCKER_BIN" ps -a --no-trunc --format \
        'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'; then
        incident_record_included "$pack_dir" containers/ps.txt
    else
        status=$?
        incident_record_missing "$pack_dir" docker "docker ps 失败（退出码 $status）"
    fi

    if capture_within_budget "$pack_dir" "containers/$CONTAINER-inspect.json" 10 \
        "$DOCKER_BIN" inspect "$CONTAINER"; then
        incident_record_included "$pack_dir" "containers/$CONTAINER-inspect.json"
    else
        incident_record_missing "$pack_dir" "container:$CONTAINER" \
            "docker inspect 失败（退出码 $?）"
    fi

    if capture_within_budget "$pack_dir" "containers/$CONTAINER.log" 15 \
        "$DOCKER_BIN" logs --since "$window_start" --until "$window_end" \
        --tail 50000 "$CONTAINER"; then
        incident_record_included "$pack_dir" "containers/$CONTAINER.log"
    else
        incident_record_missing "$pack_dir" "container-log:$CONTAINER" \
            "docker logs 失败（退出码 $?）"
    fi
}

capture_threaddump() {
    local pack_dir="$1" sigquit_at status wait remaining kill_rc=0
    remaining="$(budget_remaining)"
    if [ "$remaining" -le 0 ]; then
        incident_record_missing "$pack_dir" threaddump \
            "取证耗时预算 ${CAPTURE_BUDGET_SECONDS}s 已耗尽"
        return 0
    fi
    sigquit_at="$(date -Is)"
    if incident_have timeout; then
        timeout "$remaining" "$DOCKER_BIN" kill --signal=SIGQUIT "$CONTAINER" \
            >/dev/null 2>&1 || kill_rc=$?
    else
        "$DOCKER_BIN" kill --signal=SIGQUIT "$CONTAINER" >/dev/null 2>&1 \
            || kill_rc=$?
    fi
    if [ "$kill_rc" -ne 0 ]; then
        incident_record_missing "$pack_dir" threaddump \
            "SIGQUIT 发送失败（退出码 $kill_rc）"
        return 0
    fi
    printf 'signal: SIGQUIT\ncontainer: %s\nsent_at: %s\n' \
        "$CONTAINER" "$sigquit_at" > "$pack_dir/containers/sigquit.txt"
    incident_record_included "$pack_dir" containers/sigquit.txt

    wait="$THREADDUMP_WAIT_SECONDS"
    remaining="$(budget_remaining)"
    [ "$wait" -le "$remaining" ] || wait="$remaining"
    [ "$wait" -gt 0 ] && sleep "$wait"

    if capture_within_budget "$pack_dir" app/threaddump.log 10 \
        "$DOCKER_BIN" logs --since "$sigquit_at" --tail 20000 "$CONTAINER"; then
        incident_record_included "$pack_dir" app/threaddump.log
    else
        status=$?
        incident_record_missing "$pack_dir" threaddump \
            "SIGQUIT 后读取线程栈失败（退出码 $status）"
    fi
}

resolve_app_log_dir() {
    local source
    if [ -n "$APP_LOG_DIR" ]; then
        printf '%s\n' "$APP_LOG_DIR"
        return 0
    fi
    if incident_have "$DOCKER_BIN"; then
        source="$("$DOCKER_BIN" inspect -f \
            "{{range .Mounts}}{{if eq .Destination \"$APP_LOG_CONTAINER_DIR\"}}{{.Source}}{{end}}{{end}}" \
            "$APP_LOG_CONTAINER" 2>/dev/null || true)"
        if [ -n "$source" ]; then
            printf '%s\n' "$source"
            return 0
        fi
    fi
    return 1
}

# 自动包只记录应用日志元数据，不复制日志内容。
capture_app_metadata() {
    local pack_dir="$1" source
    source="$(resolve_app_log_dir)" || source=""
    printf 'window_start: %s\nwindow_end: %s\nsource: %s\n' \
        "$window_start" "$window_end" "${source:-unresolved}" > "$pack_dir/app/window.txt"
    incident_record_included "$pack_dir" app/window.txt

    if [ -z "$source" ] || [ ! -d "$source" ]; then
        incident_record_missing "$pack_dir" app-logs \
            "应用日志目录不可用（${source:-未解析到 docker 卷}）"
        return 0
    fi

    printf 'file\tsize\tmtime\tcopied\n' > "$pack_dir/app/log-files.txt"
    { find "$source" -maxdepth 1 -type f \
        \( -name 'application.log' -o -name 'application.*' \) \
        -printf '%f\t%s\t%T@\n' 2>/dev/null || true; } \
        | sort -t $'\t' -k3,3nr \
        | awk -F '\t' '{ printf "%s\t%s\t%s\tno (auto 包只记录元数据)\n", $1, $2, $3 }' \
        >> "$pack_dir/app/log-files.txt"
    incident_record_included "$pack_dir" app/log-files.txt
    if [ "$(wc -l < "$pack_dir/app/log-files.txt")" -le 1 ]; then
        incident_record_missing "$pack_dir" app-logs \
            "目录内没有 application.log 或轮转文件（$source）"
    fi
}

capture_db() {
    local pack_dir="$1" status
    local db_host db_port db_name db_user db_pass
    db_host="${DB_HOST:-$(incident_env_value DB_HOST "$ENV_FILE")}"; db_host="${db_host:-127.0.0.1}"
    db_port="${DB_PORT:-$(incident_env_value DB_PORT "$ENV_FILE")}"; db_port="${db_port:-3306}"
    db_name="${DB_NAME:-$(incident_env_value DB_NAME "$ENV_FILE")}"; db_name="${db_name:-hardware_mall}"
    db_user="${DB_USERNAME:-$(incident_env_value DB_USERNAME "$ENV_FILE")}"; db_user="${db_user:-hardware_mall}"
    db_pass="${MYSQL_PWD:-${DB_PASSWORD:-$(incident_env_value DB_PASSWORD "$ENV_FILE")}}"

    if ! incident_have "$MYSQL_BIN"; then
        incident_record_missing "$pack_dir" mysql "mysql 客户端不可用（$MYSQL_BIN）"
        return 0
    fi
    if [ -z "$db_pass" ]; then
        incident_record_missing "$pack_dir" mysql "缺少 DB_PASSWORD / MYSQL_PWD"
        return 0
    fi

    if MYSQL_PWD="$db_pass" capture_within_budget "$pack_dir" db/processlist.txt 10 \
        "$MYSQL_BIN" --protocol=TCP -h "$db_host" -P "$db_port" -u "$db_user" \
        "$db_name" -e "SHOW FULL PROCESSLIST;"; then
        incident_record_included "$pack_dir" db/processlist.txt
    else
        status=$?
        incident_record_missing "$pack_dir" mysql-processlist \
            "SHOW FULL PROCESSLIST 失败（退出码 $status）"
    fi
}

capture_cache() {
    local pack_dir="$1" status
    local redis_host redis_port redis_pass
    redis_host="${REDIS_HOST:-$(incident_env_value REDIS_HOST "$ENV_FILE")}"; redis_host="${redis_host:-127.0.0.1}"
    redis_port="${REDIS_PORT:-$(incident_env_value REDIS_PORT "$ENV_FILE")}"; redis_port="${redis_port:-6379}"
    redis_pass="${REDIS_PASSWORD:-$(incident_env_value REDIS_PASSWORD "$ENV_FILE")}"

    if ! incident_have "$REDIS_CLI_BIN"; then
        incident_record_missing "$pack_dir" redis "redis-cli 不可用（$REDIS_CLI_BIN）"
        return 0
    fi

    local auth_env=()
    if [ -n "$redis_pass" ]; then
        auth_env=(env REDISCLI_AUTH="$redis_pass")
    fi
    if capture_within_budget "$pack_dir" cache/info.txt 10 \
        "${auth_env[@]}" "$REDIS_CLI_BIN" -h "$redis_host" -p "$redis_port" INFO; then
        incident_record_included "$pack_dir" cache/info.txt
    else
        status=$?
        incident_record_missing "$pack_dir" redis "redis-cli INFO 失败（退出码 $status）"
    fi
}

capture_network() {
    local pack_dir="$1" status
    if incident_have "$SS_BIN"; then
        if capture_within_budget "$pack_dir" network/ss-summary.txt 5 "$SS_BIN" -s; then
            incident_record_included "$pack_dir" network/ss-summary.txt
        else
            incident_record_missing "$pack_dir" ss-summary "ss -s 失败（退出码 $?）"
        fi
        if capture_within_budget "$pack_dir" network/ss-tcp.txt 5 "$SS_BIN" -tan; then
            incident_record_included "$pack_dir" network/ss-tcp.txt
        else
            incident_record_missing "$pack_dir" ss-tcp "ss -tan 失败（退出码 $?）"
        fi
    else
        incident_record_missing "$pack_dir" ss "ss 不可用（$SS_BIN）"
    fi

    if [ -r "$PROC_NET_DEV_FILE" ] \
        && cp "$PROC_NET_DEV_FILE" "$pack_dir/network/proc-net-dev.txt" 2>/dev/null; then
        incident_record_included "$pack_dir" network/proc-net-dev.txt
    else
        incident_record_missing "$pack_dir" proc-net-dev \
            "$PROC_NET_DEV_FILE 不可读或复制失败"
    fi

    if incident_have "$CONNTRACK_BIN"; then
        if capture_within_budget "$pack_dir" network/conntrack.txt 5 \
            "$CONNTRACK_BIN" -L; then
            incident_record_included "$pack_dir" network/conntrack.txt
        else
            status=$?
            incident_record_missing "$pack_dir" conntrack \
                "conntrack -L 失败（退出码 $status）"
        fi
    else
        incident_record_missing "$pack_dir" conntrack "conntrack 不可用（$CONNTRACK_BIN）"
    fi
}

capture_host_snapshot "$pack"
capture_containers "$pack"
capture_threaddump "$pack"
capture_app_metadata "$pack"
capture_db "$pack"
capture_cache "$pack"
capture_network "$pack"

incident_finalize_pack "$pack"
finalized=1

printf '%s\n' "$pack"
incident_log "auto evidence pack written: $pack (trigger=$trigger_value)"
