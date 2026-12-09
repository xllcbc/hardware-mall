#!/usr/bin/env bash
# 事故证据包的保留与清理：由 root cron 每天 04:30 调用。
#
# 用法:
#   sudo bash prune-evidence.sh [--apply|--dry-run]
#
# 默认 dry-run，只列出 would delete，不做任何修改；--apply 才真正删除。
#
# 保留策略（先到者为准）:
#   - 包目录 mtime 超过 PRUNE_RETENTION_DAYS（默认 30）天；
#   - 所有包总量超过 PRUNE_MAX_BYTES（默认 1GB，1073741824 字节）。
# 超限时先删最旧的 auto 包，再删最旧的 manual 包，各自从旧到新。
# latest 指向的包永不删除；latest 目标已不存在（或 latest 缺失）时重新指向最新的包，
# 没有包可指时删除悬空的 latest 软链。
#
# 环境变量:
#   INCIDENT_ROOT         证据根目录，默认 /var/log/hardware-mall/incidents
#   PRUNE_RETENTION_DAYS  保留天数，默认 30
#   PRUNE_MAX_BYTES       总量上限（字节），默认 1073741824 (1GB)
#   PRUNE_LOG             清理日志，默认 /var/log/hardware-mall/prune.log
#
# 删除记录以“时间 + 动作 + 包名 + 大小 + 原因”追加到 PRUNE_LOG；dry-run 不写日志。
# 只处理 <YYYYMMDD-HHMMSS>-auto 与 <YYYYMMDD-HHMMSS>-manual 目录，
# 其他目录、文件与 /root、/tmp 下的内容一律不碰。不接入 CI。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/incident-common.sh
. "$SCRIPT_DIR/lib/incident-common.sh"

RETENTION_DAYS="${PRUNE_RETENTION_DAYS:-$INCIDENT_PRUNE_RETENTION_DAYS}"
MAX_BYTES="${PRUNE_MAX_BYTES:-$INCIDENT_PRUNE_MAX_BYTES}"
LOG_FILE="${PRUNE_LOG:-$INCIDENT_PRUNE_LOG_FILE}"
APPLY=0

usage() {
    cat <<'EOF'
用法: sudo bash prune-evidence.sh [--apply|--dry-run]

默认 dry-run：只列出 would delete，不删除任何目录；--apply 才真正删除。
由 root cron 每天 04:30 调用，例如：
  30 4 * * * bash /opt/hardware-mall/scripts/ops/prune-evidence.sh --apply
保留 30 天或 1GB，先到者为准；超限时先删最旧的 auto，再删最旧的 manual。
latest 指向的包永不删除；latest 缺失或目标丢失后重新指向最新的包。
环境变量: INCIDENT_ROOT, PRUNE_RETENTION_DAYS, PRUNE_MAX_BYTES, PRUNE_LOG。
EOF
}

int_or_default() {
    case "${1-}" in
        ''|*[!0-9]*) printf '%s\n' "$2" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --apply) APPLY=1; shift ;;
        --dry-run) APPLY=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) incident_die "unknown argument: $1" ;;
    esac
done

RETENTION_DAYS="$(int_or_default "$RETENTION_DAYS" "$INCIDENT_PRUNE_RETENTION_DAYS")"
MAX_BYTES="$(int_or_default "$MAX_BYTES" "$INCIDENT_PRUNE_MAX_BYTES")"

root="$(incident_root)"
now_epoch="$(date +%s)"
cutoff=$((now_epoch - RETENTION_DAYS * 86400))

if [ "$APPLY" -eq 1 ]; then
    printf '[prune] mode=apply root=%s retention_days=%s max_bytes=%s\n' \
        "$root" "$RETENTION_DAYS" "$MAX_BYTES"
else
    printf '[prune] mode=dry-run root=%s retention_days=%s max_bytes=%s\n' \
        "$root" "$RETENTION_DAYS" "$MAX_BYTES"
fi

# ---- 枚举证据包 -------------------------------------------------------------

pack_names=()
declare -A pack_mtime=() pack_role=() pack_size=()

if [ -d "$root" ]; then
    while IFS=$'\t' read -r mtime name; do
        [ -n "$name" ] || continue
        # 只认契约内的包名，其他历史目录与临时目录一律不碰。
        case "$name" in
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-auto| \
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]-manual) ;;
            *) continue ;;
        esac
        [ -d "$root/$name" ] && [ ! -L "$root/$name" ] || continue
        # 按表观大小累计（证据包是文本日志，非稀疏，与磁盘占用近似一致）。
        size="$(du -sb -- "$root/$name" 2>/dev/null | awk 'NR == 1 {print $1}')"
        size="$(int_or_default "${size:-}" 0)"
        # find 已按 mtime 从旧到新排序，这里保持插入顺序。
        pack_names+=("$name")
        pack_mtime["$name"]="$mtime"
        pack_role["$name"]="${name##*-}"
        pack_size["$name"]="$size"
    done < <(find "$root" -maxdepth 1 -mindepth 1 -type d \
        -printf '%T@\t%f\n' 2>/dev/null | sort -n -k1,1 -k2,2)
fi

total_bytes=0
for name in "${pack_names[@]}"; do
    total_bytes=$((total_bytes + pack_size[$name]))
done

# ---- latest 保护 ------------------------------------------------------------

latest_name=""
latest_link_ok=0
if [ -L "$root/latest" ]; then
    latest_link_ok=1
    latest_name="$(readlink -- "$root/latest" 2>/dev/null || true)"
    # 去掉尾随斜杠后再取末段，避免 'latest -> <pack>/' 被当成空目标而失去保护。
    latest_name="$(printf '%s' "$latest_name" | sed 's:/*$::')"
    latest_name="${latest_name##*/}"
fi

pack_exists() {
    local name="$1"
    [ -n "$name" ] && [ -d "$root/$name" ] && [ ! -L "$root/$name" ]
}

# latest 目标存在时保护它；目标丢失（悬空）留给重指逻辑处理。
protected=""
if [ "$latest_link_ok" -eq 1 ] && pack_exists "$latest_name"; then
    protected="$latest_name"
fi

# ---- 选出要删除的包 ---------------------------------------------------------

declare -A selected=() selected_reason=()
selected_bytes=0
plan=()

select_pack() {
    local name="$1" reason="$2"
    [ -n "${selected[$name]:-}" ] && return 0
    [ "$name" = "$protected" ] && return 0
    selected["$name"]=1
    selected_reason["$name"]="$reason"
    selected_bytes=$((selected_bytes + pack_size[$name]))
}

# 条件一：超龄。所有超龄包都要删（latest 除外），与容量无关。
for name in "${pack_names[@]}"; do
    if awk -v m="${pack_mtime[$name]}" -v c="$cutoff" 'BEGIN{exit !(m + 0 < c + 0)}'; then
        select_pack "$name" age
    fi
done

# 条件二：超量。仍超限时按“先 auto 后 manual、各自从旧到新”继续删。
remaining=$((total_bytes - selected_bytes))
if [ "$remaining" -gt "$MAX_BYTES" ]; then
    for role in auto manual; do
        for name in "${pack_names[@]}"; do
            [ "${pack_role[$name]}" = "$role" ] || continue
            [ "$remaining" -gt "$MAX_BYTES" ] || break 2
            [ -n "${selected[$name]:-}" ] && continue
            [ "$name" = "$protected" ] && continue
            select_pack "$name" quota
            remaining=$((remaining - pack_size[$name]))
        done
    done
fi

# 删除顺序：先 auto 再 manual，各自从旧到新（pack_names 已按 mtime 升序）。
for role in auto manual; do
    for name in "${pack_names[@]}"; do
        [ "${pack_role[$name]}" = "$role" ] || continue
        [ -n "${selected[$name]:-}" ] || continue
        plan+=("$name")
    done
done

# ---- 输出与执行 -------------------------------------------------------------

deleted=0
failed=0
prune_log() {
    printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG_FILE"
}

if [ "$APPLY" -eq 1 ]; then
    mkdir -p "$(dirname "$LOG_FILE")" \
        || incident_die "cannot create prune log dir: $(dirname "$LOG_FILE")"
fi

if [ -n "$protected" ]; then
    printf 'kept latest: %s\n' "$protected"
fi

for name in "${plan[@]}"; do
    reason="${selected_reason[$name]}"
    if [ "$APPLY" -eq 1 ]; then
        if rm -rf -- "$root/$name"; then
            deleted=$((deleted + 1))
            prune_log "deleted $name size_bytes=${pack_size[$name]} reason=$reason"
            printf 'deleted: %s\n' "$name"
        else
            failed=1
            prune_log "failed $name size_bytes=${pack_size[$name]} reason=$reason"
            printf 'failed to delete: %s\n' "$name" >&2
        fi
    else
        printf 'would delete: %s\n' "$name"
    fi
done

if [ "${#plan[@]}" -eq 0 ]; then
    printf 'nothing to delete\n'
fi

# ---- latest 重指 ------------------------------------------------------------

# 删除后（dry-run 为计划删除后）最新的存活包；没有任何包时为空。
newest_survivor=""
for name in "${pack_names[@]}"; do
    [ -n "${selected[$name]:-}" ] && continue
    [ "$APPLY" -eq 1 ] && ! pack_exists "$name" && continue
    newest_survivor="$name"
done

# latest 从未建立（或已被外部删除）时同样重指，让“最近一次”契约恢复。
if [ "$latest_link_ok" -eq 0 ] && [ ! -e "$root/latest" ]; then
    if [ -n "$newest_survivor" ]; then
        if [ "$APPLY" -eq 1 ]; then
            incident_update_latest "$root/$newest_survivor"
            prune_log "latest -> $newest_survivor"
            printf 'created latest: %s\n' "$newest_survivor"
        else
            printf 'would create latest: %s\n' "$newest_survivor"
        fi
    fi
elif [ "$latest_link_ok" -eq 1 ] && ! pack_exists "$latest_name"; then
    if [ -n "$newest_survivor" ]; then
        if [ "$APPLY" -eq 1 ]; then
            incident_update_latest "$root/$newest_survivor"
            prune_log "latest -> $newest_survivor"
            printf 'repoint latest: %s -> %s\n' "${latest_name:-none}" "$newest_survivor"
        else
            printf 'would repoint latest: %s -> %s\n' \
                "${latest_name:-none}" "$newest_survivor"
        fi
    elif [ "$APPLY" -eq 1 ]; then
        rm -f -- "$root/latest"
        prune_log "latest -> none"
        printf 'removed dangling latest: %s\n' "${latest_name:-none}"
    else
        printf 'would remove dangling latest: %s\n' "${latest_name:-none}"
    fi
fi

# ---- 汇总 -------------------------------------------------------------------

remaining_bytes=$((total_bytes - selected_bytes))
if [ "$APPLY" -eq 1 ]; then
    # 以实际存活量为准：删除失败时 remaining 会比计划大。
    remaining_bytes=0
    for name in "${pack_names[@]}"; do
        pack_exists "$name" || continue
        remaining_bytes=$((remaining_bytes + pack_size[$name]))
    done
fi
printf 'summary: total_bytes=%s remaining_bytes=%s deleted=%s planned=%s\n' \
    "$total_bytes" "$remaining_bytes" "$deleted" "${#plan[@]}"

[ "$failed" -eq 0 ]
