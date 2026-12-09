#!/usr/bin/env bash
# 宿主机一次性安装：root cron 自动取证/清理任务与 logrotate 配置。
#
# 用法:
#   sudo bash install-ops.sh [--apply|--dry-run]
#
# 默认 dry-run：打印将要写入的 cron 块与 logrotate 配置，不修改系统。
# --apply：创建/收紧日志目录为 0700、写入 logrotate 配置、更新 root crontab
# 的标记块。安装前检查 docker、curl 与取证脚本，安装后自检日志目录权限、
# cron 内容与 logrotate 语法。重复执行不会重复追加 cron 行。
#
# 只允许 root 执行（含 dry-run）：安装目标都在 root 的 crontab 与 /etc 下。
#
# 环境变量（测试与非常规安装使用）:
#   OPS_DIR         运维脚本目录，默认 /opt/hardware-mall/scripts/ops
#   LOG_DIR         运行时日志目录，默认 /var/log/hardware-mall
#   LOGROTATE_CONF  logrotate 配置路径，默认 /etc/logrotate.d/hardware-mall
#   ID_BIN / DOCKER_BIN / CURL_BIN / CRONTAB_BIN / LOGROTATE_BIN / STAT_BIN
#                   外部命令覆盖，供 stub 测试使用
#
# 不接入 CI。
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/incident-common.sh
. "$SCRIPT_DIR/lib/incident-common.sh"

OPS_DIR="${OPS_DIR:-/opt/hardware-mall/scripts/ops}"
LOG_DIR="${LOG_DIR:-$(dirname "$INCIDENT_PRUNE_LOG_FILE")}"
LOGROTATE_CONF="${LOGROTATE_CONF:-/etc/logrotate.d/hardware-mall}"

ID_BIN="${ID_BIN:-id}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
CURL_BIN="${CURL_BIN:-curl}"
CRONTAB_BIN="${CRONTAB_BIN:-crontab}"
STAT_BIN="${STAT_BIN:-stat}"
LOGROTATE_BIN="${LOGROTATE_BIN:-logrotate}"

# 用固定标记包住 cron 块：重复安装时先删旧块再写新块，不会叠加。
CRON_BEGIN="# BEGIN hardware-mall ops (managed by scripts/ops/install-ops.sh)"
CRON_END="# END hardware-mall ops"

APPLY=0

usage() {
    cat <<'EOF'
用法: sudo bash install-ops.sh [--apply|--dry-run]

默认 dry-run：只打印将要写入的 cron 块与 logrotate 配置，不修改系统。
--apply：安装 root cron（每分钟自动取证、每天 04:30 清理）与 logrotate。
安装前检查 docker、curl 与取证脚本，安装后自检日志目录 0700、cron 内容
与 logrotate 语法。重复执行 --apply 不会重复追加 cron 行。
环境变量: OPS_DIR, LOG_DIR, LOGROTATE_CONF,
ID_BIN, DOCKER_BIN, CURL_BIN, CRONTAB_BIN, LOGROTATE_BIN, STAT_BIN。
EOF
}

install_log() {
    # 计划与动作说明走 stdout（便于预览和管道），错误走 stderr；退出码 2
    # 与 scripts/ops 下其他脚本保持一致。
    printf '[install] %s\n' "$*"
}

install_die() {
    printf '[install] ERROR: %s\n' "$*" >&2
    exit 2
}

# ---- 参数与权限 --------------------------------------------------------------

while [ "$#" -gt 0 ]; do
    case "$1" in
        --apply) APPLY=1; shift ;;
        --dry-run) APPLY=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) install_die "unknown argument: $1" ;;
    esac
done

check_root() {
    local uid
    uid="$("$ID_BIN" -u 2>/dev/null || true)"
    if [ "$uid" != "0" ]; then
        install_die "必须以 root 执行（当前 uid=${uid:-unknown}），请使用 sudo"
    fi
}

# ---- 计划内容 ----------------------------------------------------------------

cron_entries() {
    printf '* * * * * %s >> %s 2>&1\n' \
        "$OPS_DIR/auto-capture.sh" "$LOG_DIR/watchdog.log"
    printf '30 4 * * * %s --apply >> %s 2>&1\n' \
        "$OPS_DIR/prune-evidence.sh" "$LOG_DIR/prune.log"
}

cron_block() {
    printf '%s\n' "$CRON_BEGIN"
    cron_entries
    printf '%s\n' "$CRON_END"
}

logrotate_content() {
    cat <<EOF
# Managed by scripts/ops/install-ops.sh — do not edit by hand.
# 只轮转运行时日志；事故证据包由 prune-evidence.sh 按保留策略清理。
# watchdog.log 来自自动取证 cron，prune.log 来自清理 cron，
# backup.log 来自既有数据库备份任务（本脚本不负责安装该任务）。
$LOG_DIR/watchdog.log
$LOG_DIR/prune.log
$LOG_DIR/backup.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
}

# ---- 自检 --------------------------------------------------------------------

check_tool() {
    local bin="$1" name="$2"
    incident_have "$bin" || install_die "缺少 $name（$bin），请先安装后再运行"
}

check_scripts() {
    local script
    for script in auto-capture.sh prune-evidence.sh manual-capture.sh; do
        [ -x "$OPS_DIR/$script" ] \
            || install_die "取证脚本不可执行: $OPS_DIR/$script"
    done
}

validate_logrotate_content() {
    local work
    work="$(mktemp -d "${TMPDIR:-/tmp}/hardware-mall-install.XXXXXX")" \
        || install_die "无法创建临时校验目录"
    logrotate_content > "$work/hardware-mall"
    if ! run_logrotate_debug "$work/hardware-mall"; then
        rm -rf "$work"
        install_die "logrotate 语法校验失败"
    fi
    rm -rf "$work"
}

# 安装后的语法自检直接针对最终路径，确认写入结果仍然可解析。
verify_installed_logrotate() {
    [ -f "$LOGROTATE_CONF" ] \
        || install_die "logrotate 配置不存在: $LOGROTATE_CONF"
    run_logrotate_debug "$LOGROTATE_CONF" \
        || install_die "logrotate 安装后语法校验失败: $LOGROTATE_CONF"
}

run_logrotate_debug() {
    local file="$1"
    incident_have "$LOGROTATE_BIN" \
        || install_die "缺少 logrotate（$LOGROTATE_BIN）"
    # -d 不写状态文件、不轮转；stdout 的调试输出忽略，错误留在 stderr。
    "$LOGROTATE_BIN" -d "$file" >/dev/null
}

verify_log_dir() {
    local mode
    [ -d "$LOG_DIR" ] || install_die "日志目录不存在: $LOG_DIR"
    mode="$("$STAT_BIN" -c '%a' "$LOG_DIR" 2>/dev/null || true)"
    [ "$mode" = "700" ] \
        || install_die "日志目录权限应为 0700，实际 ${mode:-unknown}: $LOG_DIR"
}

read_crontab() {
    local output rc=0
    output="$(LC_ALL=C "$CRONTAB_BIN" -l 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        printf '%s\n' "$output"
        return 0
    fi
    # crontab -l 在“尚无 crontab”时同样返回非零；只有这种输出能安全视为空，
    # 其他读取失败绝不能当作空表，否则后续写入会覆盖 root 的其他任务。
    case "$output" in
        *"no crontab"*) return 0 ;;
        *) install_die "读取 root crontab 失败（退出码 $rc）：$output" ;;
    esac
}

# 标记块残缺（只有 BEGIN 或只有 END）时先失败：直接追加或剥离都可能误删
# 或复制用户的 cron 行，必须由人先修复，脚本不替人猜。
check_cron_markers() {
    local current begin_count end_count
    current="$(read_crontab)"
    begin_count="$(printf '%s\n' "$current" | grep -cxF -- "$CRON_BEGIN" || true)"
    end_count="$(printf '%s\n' "$current" | grep -cxF -- "$CRON_END" || true)"
    [ "$begin_count" -eq "$end_count" ] || install_die \
        "crontab 标记块不完整（BEGIN=$begin_count END=$end_count），请先手动修复后再安装"
}

# 删除所有完整的标记块。调用前 check_cron_markers 已保证 BEGIN/END 数量
# 相等，因此不会因为残缺块而误删标记块之后的用户任务。
strip_cron_block() {
    awk -v begin="$CRON_BEGIN" -v end="$CRON_END" '
        $0 == begin { skip = 1; next }
        $0 == end { skip = 0; next }
        skip { next }
        { print }
    '
}

build_crontab() {
    local stripped
    stripped="$(printf '%s\n' "${1-}" | strip_cron_block)"
    if [ -n "$stripped" ]; then
        printf '%s\n\n' "$stripped"
    fi
    cron_block
}

verify_cron() {
    local current begin_count end_count entry count
    current="$(read_crontab)"
    begin_count="$(printf '%s\n' "$current" | grep -cxF -- "$CRON_BEGIN" || true)"
    end_count="$(printf '%s\n' "$current" | grep -cxF -- "$CRON_END" || true)"
    if [ "$begin_count" -ne 1 ] || [ "$end_count" -ne 1 ]; then
        install_die "cron 自检失败：标记块数量异常（BEGIN=$begin_count END=$end_count）"
    fi
    while IFS= read -r entry; do
        count="$(printf '%s\n' "$current" | grep -cxF -- "$entry" || true)"
        [ "$count" -eq 1 ] \
            || install_die "cron 自检失败：'$entry' 出现 $count 次"
    done < <(cron_entries)
}

# ---- 安装动作 ----------------------------------------------------------------

ensure_log_dir() {
    (umask 077 && mkdir -p "$LOG_DIR") \
        || install_die "无法创建日志目录: $LOG_DIR"
    chmod 0700 "$LOG_DIR" || install_die "无法设置日志目录权限: $LOG_DIR"
    install_log "日志目录就绪: $LOG_DIR (0700)"
}

install_logrotate_config() {
    local dir tmp
    dir="$(dirname "$LOGROTATE_CONF")"
    (umask 022 && mkdir -p "$dir") \
        || install_die "无法创建 logrotate 配置目录: $dir"
    # 临时文件放在配置目录的父目录：logrotate 会把 include 目录里的所有文件
    # 都当作配置解析，半写入的临时文件不能被它看到；父目录通常同一文件系统，
    # mv 仍是原子替换。
    tmp="$(umask 022 && mktemp "$(dirname "$dir")/.hardware-mall.XXXXXX")" \
        || install_die "无法创建 logrotate 临时配置"
    if ! logrotate_content > "$tmp"; then
        rm -f "$tmp"
        install_die "无法写入 logrotate 临时配置: $tmp"
    fi
    chmod 0644 "$tmp" || install_die "无法设置 logrotate 配置权限: $tmp"
    mv -f "$tmp" "$LOGROTATE_CONF" \
        || install_die "无法安装 logrotate 配置: $LOGROTATE_CONF"
    install_log "已写入 logrotate 配置: $LOGROTATE_CONF"
}

install_crontab() {
    local current new
    current="$(read_crontab)"
    new="$(build_crontab "$current")"
    if [ "$new" = "$current" ]; then
        install_log "root crontab 已是最新，跳过写入"
        return 0
    fi
    printf '%s\n' "$new" | "$CRONTAB_BIN" - \
        || install_die "写入 root crontab 失败"
    install_log "已更新 root crontab 标记块"
}

print_plan() {
    printf '[install] mode=dry-run\n'
    printf '[install] log_dir=%s (0700)\n' "$LOG_DIR"
    printf '[install] logrotate_conf=%s\n' "$LOGROTATE_CONF"
    printf '[install] cron block:\n'
    cron_block
    printf '[install] logrotate content:\n'
    logrotate_content
    printf '[install] dry-run 未修改系统；使用 --apply 安装。\n'
}

apply_plan() {
    printf '[install] mode=apply\n'
    ensure_log_dir
    install_logrotate_config
    install_crontab

    # 安装后自检：只验证“安装动作会产生/改变”的产物；docker、curl 与取证
    # 脚本在修改系统前已经检查过，这里不重复。
    verify_log_dir
    verify_installed_logrotate
    verify_cron
    printf '[install] self-check: docker=ok curl=ok scripts=ok log_dir=0700 cron=ok logrotate=syntax-ok\n'
    printf '[install] 安装完成\n'
}

# ---- 主流程 ------------------------------------------------------------------

check_root
# dry-run 先输出完整计划，再执行只读自检：前置条件不满足时既有预览也有明确
# 报错，仍然不改系统。--apply 则必须先自检通过才开始修改。
if [ "$APPLY" -eq 0 ]; then
    print_plan
fi
# 只读自检：缺 docker/curl、脚本不可执行、cron 标记残缺或配置有语法错误时
# 直接失败，避免前置条件不足还留下半安装状态。
check_tool "$DOCKER_BIN" docker
check_tool "$CURL_BIN" curl
check_tool "$CRONTAB_BIN" crontab
check_scripts
check_cron_markers
validate_logrotate_content

if [ "$APPLY" -eq 1 ]; then
    apply_plan
fi
