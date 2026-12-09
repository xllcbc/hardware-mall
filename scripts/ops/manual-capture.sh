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
#   MYSQL_BIN / REDIS_CLI_BIN / DOCKER_BIN / JOURNALCTL_BIN / SS_BIN / CONNTRACK_BIN
#                         外部命令路径，供测试与非常规安装覆盖
#   ENV_FILE              默认 /opt/hardware-mall/.env
#
# 只读采集：不重启、不停止、不删除任何容器或主机服务。不接入 CI。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/incident-common.sh
. "$SCRIPT_DIR/lib/incident-common.sh"

ROLE="manual"
APP_LOG_MAX_BYTES="${APP_LOG_MAX_BYTES:-209715200}"
ENV_FILE="${ENV_FILE:-/opt/hardware-mall/.env}"
CONTAINERS="${CONTAINERS:-hw-backend hw-admin hw-redis}"
APP_LOG_CONTAINER="${APP_LOG_CONTAINER:-hw-backend}"
APP_LOG_CONTAINER_DIR="${APP_LOG_CONTAINER_DIR:-/var/log/hardware-mall}"

usage() {
    sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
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
collector_sha256="$(incident_sha256 "$collector_path")"
detected_at="${DETECTED_AT:-$window_end}"
release_tag="${RELEASE_TAG:-unknown}"
if [ "$release_tag" = "unknown" ] && [ -r /opt/hardware-mall/.current-image-tag ]; then
    release_tag="$(< /opt/hardware-mall/.current-image-tag)"
fi
image_tags="${IMAGE_TAGS:-unknown}"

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

incident_finalize_pack "$pack"

printf '%s\n' "$pack"
incident_log "manual evidence pack written: $pack"
