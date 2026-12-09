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
#   TRIGGER_INTERVAL_SECONDS 相邻两次检查的预期间隔，默认 60 秒；
#                            “持续 N 分钟”按 N × 该间隔计算，0 表示首次命中即触发
#   INCIDENT_CAPTURE_FORCE=1 绕过阈值与冷却，用于演练和测试
#   CAPTURE_BUDGET_SECONDS   单次运行（含状态采样与所有采集命令）的耗时上限，
#                            默认 30 秒；上一轮未结束时本轮直接跳过
#   THREADDUMP_WAIT_SECONDS  SIGQUIT 后等待线程栈写入日志的秒数，默认 3
#   *_BIN / *_FILE           外部命令与指标文件覆盖，供测试使用
#
# 不接入 CI。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/incident-common.sh
. "$SCRIPT_DIR/lib/incident-common.sh"
# shellcheck source=lib/incident-sources.sh
. "$SCRIPT_DIR/lib/incident-sources.sh"

ROLE="auto"
TRIGGERS=(health cpu load psi disk)

CONTAINER="${CONTAINER:-hw-backend}"
STATE_DIR="${STATE_DIR:-/var/lib/hardware-mall/watchdog}"
ENV_FILE="${ENV_FILE:-/opt/hardware-mall/.env}"
APP_LOG_DIR="${APP_LOG_DIR:-}"
APP_LOG_CONTAINER="${APP_LOG_CONTAINER:-$CONTAINER}"
APP_LOG_CONTAINER_DIR="${APP_LOG_CONTAINER_DIR:-/var/log/hardware-mall}"

DOCKER_BIN="${DOCKER_BIN:-docker}"
CURL_BIN="${CURL_BIN:-curl}"
MYSQL_BIN="${MYSQL_BIN:-mysql}"
REDIS_CLI_BIN="${REDIS_CLI_BIN:-redis-cli}"
SS_BIN="${SS_BIN:-ss}"
IP_BIN="${IP_BIN:-ip}"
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
TRIGGER_INTERVAL_SECONDS="${TRIGGER_INTERVAL_SECONDS:-60}"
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
TRIGGER_INTERVAL_SECONDS, CAPTURE_BUDGET_SECONDS, THREADDUMP_WAIT_SECONDS,
INCIDENT_CAPTURE_FORCE。
只读采集：不重启、不停止、不删除任何容器或主机服务。
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) incident_die "unknown argument: $1" ;;
    esac
done

# 只接受非负整数；非法值回退默认值（0 是合法覆盖）。
int_or_default() {
    case "${1-}" in
        ''|*[!0-9]*) printf '%s\n' "$2" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

HEALTH_FAIL_THRESHOLD="$(int_or_default "$HEALTH_FAIL_THRESHOLD" 2)"
CPU_THRESHOLD="$(int_or_default "$CPU_THRESHOLD" 50)"
CPU_SUSTAIN_MIN="$(int_or_default "$CPU_SUSTAIN_MIN" 3)"
LOAD_SUSTAIN_MIN="$(int_or_default "$LOAD_SUSTAIN_MIN" 3)"
PSI_IO_THRESHOLD="$(int_or_default "$PSI_IO_THRESHOLD" 20)"
PSI_CPU_THRESHOLD="$(int_or_default "$PSI_CPU_THRESHOLD" 20)"
PSI_SUSTAIN_MIN="$(int_or_default "$PSI_SUSTAIN_MIN" 2)"
DISK_READ_THRESHOLD_MB="$(int_or_default "$DISK_READ_THRESHOLD_MB" 20)"
DISK_READ_SUSTAIN_MIN="$(int_or_default "$DISK_READ_SUSTAIN_MIN" 5)"
COOLDOWN_MIN="$(int_or_default "$COOLDOWN_MIN" 30)"
CAPTURE_BUDGET_SECONDS="$(int_or_default "$CAPTURE_BUDGET_SECONDS" 30)"
TRIGGER_INTERVAL_SECONDS="$(int_or_default "$TRIGGER_INTERVAL_SECONDS" 60)"
THREADDUMP_WAIT_SECONDS="$(int_or_default "$THREADDUMP_WAIT_SECONDS" 3)"

if ! printf '%s' "$LOAD_MULTIPLIER" | grep -Eq '^[0-9]+([.][0-9]+)?$' \
    || ! awk -v m="$LOAD_MULTIPLIER" 'BEGIN{exit !(m + 0 > 0)}'; then
    LOAD_MULTIPLIER=2
fi

if [ -z "${CPU_CORES:-}" ]; then
    CPU_CORES="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    CPU_CORES="$(int_or_default "$CPU_CORES" 1)"
    [ "$CPU_CORES" -ge 1 ] || CPU_CORES=1
else
    CPU_CORES="$(int_or_default "$CPU_CORES" 1)"
    [ "$CPU_CORES" -ge 1 ] || CPU_CORES=1
fi

[ "$CAPTURE_BUDGET_SECONDS" -ge 1 ] || CAPTURE_BUDGET_SECONDS=30
run_deadline=$(( $(date +%s) + CAPTURE_BUDGET_SECONDS ))
run_budget_remaining() {
    local remaining=$((run_deadline - $(date +%s)))
    [ "$remaining" -ge 0 ] || remaining=0
    printf '%s\n' "$remaining"
}

# 五类触发的持续时长与 MANIFEST 时间窗集中在一张表里，新增信号只需改表和采样器。
declare -A TRIGGER_REQUIRED=(
    [health]="$HEALTH_FAIL_THRESHOLD"
    [cpu]="$CPU_SUSTAIN_MIN"
    [load]="$LOAD_SUSTAIN_MIN"
    [psi]="$PSI_SUSTAIN_MIN"
    [disk]="$DISK_READ_SUSTAIN_MIN"
)
declare -A TRIGGER_WINDOW=(
    [health]=$(( HEALTH_FAIL_THRESHOLD * TRIGGER_INTERVAL_SECONDS ))
    [cpu]=$(( CPU_SUSTAIN_MIN * TRIGGER_INTERVAL_SECONDS ))
    [load]=$(( LOAD_SUSTAIN_MIN * TRIGGER_INTERVAL_SECONDS ))
    [psi]=$(( PSI_SUSTAIN_MIN * TRIGGER_INTERVAL_SECONDS ))
    [disk]=$(( DISK_READ_SUSTAIN_MIN * TRIGGER_INTERVAL_SECONDS ))
)
for trigger in "${TRIGGERS[@]}"; do
    [ "${TRIGGER_REQUIRED[$trigger]}" -ge 1 ] || TRIGGER_REQUIRED[$trigger]=1
    [ "${TRIGGER_WINDOW[$trigger]}" -ge 60 ] || TRIGGER_WINDOW[$trigger]=60
done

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
    local limit="$HEALTH_TIMEOUT" remaining
    incident_have "$CURL_BIN" || return 1
    remaining="$(run_budget_remaining)"
    [ "$remaining" -gt 0 ] || return 1
    [ "$limit" -le "$remaining" ] || limit="$remaining"
    if "$CURL_BIN" -fsS -m "$limit" -o /dev/null "$HEALTH_URL" \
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

# 汇总整盘读取扇区。只统计 /sys/block 里的整盘，并排除 dm/md/loop 等
# 叠加设备，避免物理盘与 device-mapper 对同一份 I/O 重复计数。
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
            name = $3
            if (n > 0) {
                if (!(name in whole)) next
            } else if (name !~ /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|hd[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$/) {
                # /sys/block 不可读时只认常见物理整盘名，避免把分区和 dm 重复计入。
                next
            }
            if (name ~ /^(dm-|md|loop|ram|zram|nbd)/) next
            visible += $6
        }
        END { printf "%.0f\n", visible + 0 }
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

# ---- 容器守卫 ---------------------------------------------------------------

if ! incident_have "$DOCKER_BIN"; then
    incident_log "docker CLI 不可用（$DOCKER_BIN），跳过本次检查"
    exit 0
fi

inspect_limit="$(run_budget_remaining)"
if [ "$inspect_limit" -le 0 ]; then
    incident_log "取证预算已耗尽，无法确认容器状态，跳过本次检查"
    exit 0
fi
if incident_have timeout; then
    inspect_rc=0
    container_running="$(timeout "$inspect_limit" "$DOCKER_BIN" inspect \
        -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" || inspect_rc=$?
else
    inspect_rc=0
    container_running="$("$DOCKER_BIN" inspect -f '{{.State.Running}}' \
        "$CONTAINER" 2>/dev/null)" || inspect_rc=$?
fi
case "$container_running" in
    *true*) ;;
    *)
        # 发布窗口、已停止或 docker 守护进程不可达：不计失败、不写状态、不生成包。
        if [ "$inspect_rc" -eq 124 ]; then
            incident_log "docker inspect 超时，无法确认容器 $CONTAINER 状态，跳过本次自动取证"
        elif [ "$inspect_rc" -ne 0 ]; then
            incident_log "docker inspect 失败（退出码 $inspect_rc），跳过本次自动取证"
        else
            incident_log "容器 $CONTAINER 未运行，跳过本次自动取证"
        fi
        exit 0
        ;;
esac

(umask 077 && mkdir -p "$STATE_DIR") || incident_die "cannot create state dir: $STATE_DIR"
chmod 0700 "$STATE_DIR"

# 单次取证不允许重叠；上一轮还没跑完时直接跳过，避免整机卡死时 cron 每分钟叠加进程。
if incident_have flock; then
    exec 9>"$STATE_DIR/auto-capture.lock"
    if ! flock -n 9; then
        incident_log "上一轮自动取证尚未结束，跳过本次检查"
        exit 0
    fi
fi

now_epoch="$(date +%s)"
fired=()
fired_window=60

reset_trigger_state() {
    local trigger="$1"
    state_put "$trigger.count" 0
    [ "$trigger" = "health" ] || rm -f "$STATE_DIR/$trigger.since"
}

if [ "$INCIDENT_CAPTURE_FORCE" = "1" ]; then
    fired=(force)
else
    for trigger in "${TRIGGERS[@]}"; do
        required="${TRIGGER_REQUIRED[$trigger]}"
        count="$(state_get "$trigger.count" 0)"
        count="$(int_or_default "$count" 0)"
        ready=0
        if "sample_$trigger" "$now_epoch"; then
            if [ "$trigger" = "health" ]; then
                # health 用“连续失败次数”。
                count=$((count + 1))
                [ "$count" -ge "$required" ] && ready=1
            else
                # 其余用墙钟持续时间：首次命中只记起点，满 required × 采样间隔才触发。
                since="$(state_get "$trigger.since")"
                since="$(int_or_default "$since" 0)"
                [ "$since" -gt 0 ] || since="$now_epoch"
                state_put "$trigger.since" "$since"
                count=$((now_epoch - since))
                [ "$count" -ge $((required * TRIGGER_INTERVAL_SECONDS)) ] && ready=1
            fi
        else
            count=0
            [ "$trigger" = "health" ] || rm -f "$STATE_DIR/$trigger.since"
        fi
        state_put "$trigger.count" "$count"

        [ "$ready" -eq 1 ] || continue

        last="$(state_get "$trigger.last" 0)"
        last="$(int_or_default "$last" 0)"
        if [ $((now_epoch - last)) -lt $((COOLDOWN_MIN * 60)) ]; then
            # 冷却期内不重复取证；状态归零，冷却结束后需要重新累计。
            reset_trigger_state "$trigger"
            continue
        fi
        fired+=("$trigger")
        seconds="${TRIGGER_WINDOW[$trigger]}"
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
    reset_trigger_state "$trigger"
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
collector_sha256="$(incident_sha256_combined "$collector_path" \
    "$SCRIPT_DIR/lib/incident-common.sh" "$SCRIPT_DIR/lib/incident-sources.sh")"
release_tag="${RELEASE_TAG:-unknown}"
if [ "$release_tag" = "unknown" ] && [ -r /opt/hardware-mall/.current-image-tag ]; then
    release_tag="$(< /opt/hardware-mall/.current-image-tag)"
fi
if [ -n "${IMAGE_TAGS:-}" ]; then
    image_tags="$IMAGE_TAGS"
else
    image_limit="$(run_budget_remaining)"
    if [ "$image_limit" -gt 0 ]; then
        if incident_have timeout; then
            image_tags="$(timeout "$image_limit" "$DOCKER_BIN" inspect \
                -f '{{.Config.Image}}' "$CONTAINER" 2>/dev/null || true)"
        else
            image_tags="$("$DOCKER_BIN" inspect -f '{{.Config.Image}}' \
                "$CONTAINER" 2>/dev/null || true)"
        fi
    else
        image_tags=""
    fi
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

# capture_within_budget <pack> <relative file> <command timeout> <command...>
# 预算耗尽时记录原因并返回专用退出码，避免调用方再报一次“命令失败”。
capture_within_budget() {
    local pack_dir="$1" rel="$2" limit="$3" remaining
    shift 3
    remaining="$(run_budget_remaining)"
    if [ "$remaining" -le 0 ]; then
        incident_record_missing "$pack_dir" "$rel" \
            "取证耗时预算 ${CAPTURE_BUDGET_SECONDS}s 已耗尽"
        return "$INCIDENT_CAPTURE_BUDGET_EXHAUSTED"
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
        incident_record_capture_failure "$pack_dir" host-system \
            "系统快照采集失败" "$status"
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
        incident_record_capture_failure "$pack_dir" docker "docker ps 失败" "$status"
    fi

    if capture_within_budget "$pack_dir" "containers/$CONTAINER-inspect.json" 10 \
        "$DOCKER_BIN" inspect "$CONTAINER"; then
        incident_record_included "$pack_dir" "containers/$CONTAINER-inspect.json"
    else
        status=$?
        incident_record_capture_failure "$pack_dir" "container:$CONTAINER" \
            "docker inspect 失败" "$status"
    fi

    if capture_within_budget "$pack_dir" "containers/$CONTAINER.log" 15 \
        "$DOCKER_BIN" logs --since "$window_start" --until "$window_end" \
        --tail 50000 "$CONTAINER"; then
        incident_record_included "$pack_dir" "containers/$CONTAINER.log"
    else
        status=$?
        incident_record_capture_failure "$pack_dir" "container-log:$CONTAINER" \
            "docker logs 失败" "$status"
    fi
}

capture_threaddump() {
    local pack_dir="$1" sigquit_at status wait remaining kill_rc=0
    remaining="$(run_budget_remaining)"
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
    remaining="$(run_budget_remaining)"
    [ "$wait" -le "$remaining" ] || wait="$remaining"
    [ "$wait" -gt 0 ] && sleep "$wait"

    if capture_within_budget "$pack_dir" app/threaddump.log 10 \
        "$DOCKER_BIN" logs --since "$sigquit_at" --tail 20000 "$CONTAINER"; then
        if grep -Eq 'Full thread dump|THREAD DUMP|java\.lang\.Thread\.State' \
            "$pack_dir/app/threaddump.log" 2>/dev/null; then
            incident_record_included "$pack_dir" app/threaddump.log
        else
            incident_record_missing "$pack_dir" threaddump \
                "SIGQUIT 后未检测到线程栈内容（等待 ${THREADDUMP_WAIT_SECONDS}s）"
        fi
    else
        status=$?
        incident_record_capture_failure "$pack_dir" threaddump \
            "SIGQUIT 后读取线程栈失败" "$status"
    fi
}


capture_host_snapshot "$pack"
capture_containers "$pack"
capture_threaddump "$pack"
INCIDENT_FS_TIMEOUT="$(run_budget_remaining)" incident_capture_app_metadata "$pack"
incident_capture_db "$pack" capture_within_budget processlist
incident_capture_cache "$pack" capture_within_budget info
incident_capture_network "$pack" capture_within_budget

incident_finalize_pack "$pack"
finalized=1

printf '%s\n' "$pack"
incident_log "auto evidence pack written: $pack (trigger=$trigger_value)"
