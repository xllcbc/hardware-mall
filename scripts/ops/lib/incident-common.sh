#!/usr/bin/env bash
# 事故证据包的统一目录、MANIFEST、notes、latest 契约。
#
# 由 scripts/ops/manual-capture.sh 与后续自动取证脚本 source。只依赖 bash、
# coreutils 和 awk；所有函数通过绝对路径操作，不读取调用者的当前目录。
#
# 目录契约：
#   ${INCIDENT_ROOT:-/var/log/hardware-mall/incidents}/<YYYYMMDD-HHMMSS>-<auto|manual>/
# 包内固定六个子目录：host containers app db cache network。
# 根目录固定 MANIFEST.txt、notes.md、missing.txt；latest 指向最近一次采集。
#
# MANIFEST 字段顺序由 INCIDENT_MANIFEST_KEYS 固定，包含项 / 缺失项 / 截断项
# 以独立段落输出，缺失项必须带原因。

INCIDENT_LOG_DIR="/var/log/hardware-mall"
INCIDENT_DEFAULT_ROOT="$INCIDENT_LOG_DIR/incidents"
# 单包应用日志导出上限：200MB。所有调用方必须复用该常量，避免默认值与兜底值漂移。
INCIDENT_APP_LOG_MAX_BYTES=209715200
# 证据包保留与清理的默认值：30 天或 1GB，先到者为准（剪枝脚本与测试共用）。
INCIDENT_PRUNE_RETENTION_DAYS=30
INCIDENT_PRUNE_MAX_BYTES=1073741824
INCIDENT_PRUNE_LOG_FILE="$INCIDENT_LOG_DIR/prune.log"
# 采集预算耗尽时 use 的特殊退出码，避免调用方把“预算耗尽”误报成命令失败。
INCIDENT_CAPTURE_BUDGET_EXHAUSTED=97
INCIDENT_SUBDIRS=(host containers app db cache network)
INCIDENT_MANIFEST_KEYS=(
    incident_id
    trigger
    detected_at
    collected_at
    window_start
    window_end
    window
    hostname
    kernel
    release_tag
    image_tags
    collector_role
    collector_path
    collector_sha256
    sensitive_warning
)
INCIDENT_SENSITIVE_WARNING="本包含 JWT、openid、手机号等敏感信息，禁止上传或外发；仅 root 可读。"

incident_root() {
    printf '%s\n' "${INCIDENT_ROOT:-$INCIDENT_DEFAULT_ROOT}"
}

incident_log() {
    printf '[incident] %s\n' "$*" >&2
}

incident_die() {
    incident_log "ERROR: $*"
    exit 2
}

incident_have() {
    command -v "$1" >/dev/null 2>&1
}

# incident_env_value <KEY> [file] — 从 .env 读取单个键，不 source，避免执行任意内容。
incident_env_value() {
    local key="$1" file="${2:-${ENV_FILE:-/opt/hardware-mall/.env}}"
    [ -r "$file" ] || return 0
    sed -n "s/^${key}=//p" "$file" | tail -1 | sed 's/^"//; s/"$//; s/^'\''//; s/'\''$//'
}

# 单行化，避免 MANIFEST 因值里的换行出现伪字段。
incident_oneline() {
    local value="${1-}"
    printf '%s' "${value//$'\n'/ }" | tr '\t' ' '
}

incident_sha256() {
    local file="$1"
    if incident_have sha256sum; then
        sha256sum "$file" | awk '{print $1}'
    elif incident_have shasum; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        printf 'unknown\n'
    fi
}

# 对多个采集器文件生成一个稳定的组合摘要（按传入顺序，只覆盖内容）。
incident_sha256_combined() {
    local file
    if incident_have sha256sum; then
        { for file in "$@"; do cat "$file"; done; } | sha256sum | awk '{print $1}'
    elif incident_have shasum; then
        { for file in "$@"; do cat "$file"; done; } | shasum -a 256 | awk '{print $1}'
    else
        printf 'unknown\n'
    fi
}

incident_now_iso() {
    date -Is
}

incident_epoch_to_iso() {
    date -Is -d "@$1"
}

incident_parse_time() {
    date -d "$1" +%s 2>/dev/null
}

# incident_new_pack <auto|manual> [timestamp]
# 创建包目录、六个子目录与 MANIFEST 中间状态；成功时把包路径打印到 stdout。
incident_new_pack() {
    local role="${1:?role required}"
    local explicit_ts="${INCIDENT_TS:-}"
    local ts="${2:-${explicit_ts:-$(date +%Y%m%d-%H%M%S)}}"
    local root pack dir attempt

    case "$role" in
        auto|manual) ;;
        *) incident_die "invalid pack role: $role" ;;
    esac

    root="$(incident_root)"
    (umask 077 && mkdir -p "$root") || incident_die "cannot create incident root: $root"
    chmod 0700 "$root" || incident_die "cannot chmod incident root: $root"

    # 同一秒内重复人工取证时等到下一秒；显式 INCIDENT_TS（测试）则直接报冲突。
    for attempt in 1 2 3 4 5; do
        case "$ts" in
            [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]) ;;
            *) incident_die "invalid incident timestamp: $ts" ;;
        esac
        pack="$root/$ts-$role"
        [ ! -e "$pack" ] && break
        if [ -n "$explicit_ts" ] || [ "${2:-}" != "" ]; then
            incident_die "incident pack already exists: $pack"
        fi
        sleep 1
        ts="$(date +%Y%m%d-%H%M%S)"
    done
    if [ -e "$pack" ]; then
        incident_die "incident pack already exists: $pack"
    fi

    (umask 077 && mkdir "$pack") || incident_die "cannot create incident pack: $pack"
    chmod 0700 "$pack"

    for dir in "${INCIDENT_SUBDIRS[@]}"; do
        (umask 077 && mkdir "$pack/$dir") || incident_die "cannot create $pack/$dir"
        chmod 0700 "$pack/$dir"
    done

    (umask 077 && : > "$pack/missing.txt")
    (umask 077 && : > "$pack/MANIFEST.txt")
    (umask 077 && : > "$pack/.manifest.meta")
    (umask 077 && : > "$pack/.manifest.included")
    (umask 077 && : > "$pack/.manifest.missing")
    (umask 077 && : > "$pack/.manifest.truncated")
    chmod 0600 "$pack/missing.txt" "$pack/MANIFEST.txt" \
        "$pack/.manifest.meta" "$pack/.manifest.included" \
        "$pack/.manifest.missing" "$pack/.manifest.truncated"

    printf '%s\n' "$pack"
}

incident_manifest_set() {
    local pack="$1" key="$2" value
    value="$(incident_oneline "${3-}")"
    local state="$pack/.manifest.meta"
    local tmp="$state.tmp.$$"

    awk -F '\t' -v k="$key" -v v="$value" '
        $1 == k { print k "\t" v; found = 1; next }
        { print }
        END { if (!found) print k "\t" v }
    ' "$state" > "$tmp" || incident_die "cannot update manifest key: $key"
    mv -f "$tmp" "$state"
}

incident_manifest_get() {
    local pack="$1" key="$2"
    awk -F '\t' -v k="$key" '$1 == k { sub(/^[^\t]*\t/, ""); print; exit }' \
        "$pack/.manifest.meta"
}

incident_manifest_add() {
    local pack="$1" section="$2" value
    value="$(incident_oneline "${3-}")"
    case "$section" in
        included|missing|truncated) ;;
        *) incident_die "invalid manifest section: $section" ;;
    esac
    printf '%s\n' "$value" >> "$pack/.manifest.$section"
}

incident_record_included() {
    local pack="$1" path="$2"
    incident_manifest_add "$pack" included "$path"
}

# incident_record_missing <pack> <item> <reason>
# 同时写入 missing.txt 与 MANIFEST 的缺失项，原因不可为空。
incident_record_missing() {
    local pack="$1" item="$2" reason
    reason="$(incident_oneline "${3:-原因未知}")"
    printf '%s: %s\n' "$item" "$reason" >> "$pack/missing.txt"
    incident_manifest_add "$pack" missing "$item: $reason"
}

incident_record_truncated() {
    local pack="$1" item="$2" reason
    reason="$(incident_oneline "${3:-}")"
    incident_manifest_add "$pack" truncated "$item: $reason"
}

# incident_record_capture_failure <pack> <item> <label> <status>
# 预算耗尽已经由 capture 包装记录过，不能重复报成命令失败。
incident_record_capture_failure() {
    local pack="$1" item="$2" label="$3" status="$4"
    [ "$status" -eq "$INCIDENT_CAPTURE_BUDGET_EXHAUSTED" ] && return 0
    incident_record_missing "$pack" "$item" "$label（退出码 $status）"
}

# incident_capture <pack> <relative file> <timeout seconds> <command...>
# 把命令输出写入包内文件；返回命令退出码。命令不存在时返回 127。
incident_capture() {
    local pack="$1" rel="$2" limit="$3"
    shift 3
    local out="$pack/$rel"
    mkdir -p "$(dirname "$out")"
    if incident_have timeout; then
        timeout "$limit" "$@" > "$out" 2>&1
    else
        "$@" > "$out" 2>&1
    fi
}

incident_write_notes() {
    local pack="$1"
    local id trigger window hostname collector
    id="$(incident_manifest_get "$pack" incident_id)"
    trigger="$(incident_manifest_get "$pack" trigger)"
    window="$(incident_manifest_get "$pack" window)"
    hostname="$(incident_manifest_get "$pack" hostname)"
    collector="$(incident_manifest_get "$pack" collector_role)"

    (umask 077 && cat > "$pack/notes.md") <<EOF
# 事故取证记录：$id

- 触发方式：$trigger
- 采集脚本：$collector
- 时间窗：$window
- 主机：$hostname
- 采集人：（待填写）

## 摘要

（一句话说明现象、影响范围和发生时间。）

## 时间线

| 时间 | 事件 | 证据 |
| --- | --- | --- |
|  |  |  |

## 证据

- 采集清单与缺失原因见 \`MANIFEST.txt\` 与 \`missing.txt\`。
- 系统与 journal：\`host/\`
- 容器状态与日志：\`containers/\`
- 应用日志窗口：\`app/\`
- MySQL：\`db/\`
- Redis：\`cache/\`
- 网络：\`network/\`

## 已排除假设

（写清排除了什么、依据哪份证据。）

## 根因

（未确认时写“待确认”，不要留空。）

## 行动项

- [ ]

## 验证

（补救后如何验证，以及观察窗口。）
EOF
    chmod 0600 "$pack/notes.md"
}

incident_update_latest() {
    local pack="$1" root name tmp
    root="$(dirname "$pack")"
    name="$(basename "$pack")"
    tmp="$root/.latest.tmp.$$"
    ln -sfn "$name" "$tmp" || incident_die "cannot create latest symlink"
    mv -Tf "$tmp" "$root/latest" || incident_die "cannot update latest symlink"
}

# 写最终 MANIFEST、刷新 collected_at、更新 latest，并收紧权限。
incident_finalize_pack() {
    local pack="$1" key value section
    incident_manifest_set "$pack" collected_at "$(incident_now_iso)"

    {
        printf '# 五金商城事故证据 MANIFEST\n'
        printf '# 行格式 key: value；缺失项必须带原因。\n'
        for key in "${INCIDENT_MANIFEST_KEYS[@]}"; do
            value="$(incident_manifest_get "$pack" "$key")"
            [ -n "$value" ] || value="unknown"
            printf '%s: %s\n' "$key" "$value"
        done
        for section in included missing truncated; do
            printf '\n%s:\n' "$section"
            if [ -s "$pack/.manifest.$section" ]; then
                sed 's/^/  - /' "$pack/.manifest.$section"
            else
                printf '  - (none)\n'
            fi
        done
    } > "$pack/MANIFEST.txt"
    chmod 0600 "$pack/MANIFEST.txt"

    incident_write_notes "$pack"
    incident_update_latest "$pack"
    chmod -R u=rwX,go= "$pack"
    chmod 0700 "$pack" "$(dirname "$pack")"
    rm -f "$pack/.manifest.meta" "$pack/.manifest.included" \
        "$pack/.manifest.missing" "$pack/.manifest.truncated"
}
