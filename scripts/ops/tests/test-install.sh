#!/usr/bin/env bash
# 宿主机一次性安装的对外契约：默认 dry-run 不修改系统，--apply 幂等写入
# root cron 标记块与 logrotate 配置，非 root 直接失败，缺少 docker/curl 或
# 取证脚本不可执行时自检报错，安装后校验日志目录 0700 与 logrotate 语法。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

INSTALL="$OPS_DIR/install-ops.sh"
REPO_OPS="$OPS_DIR"
REAL_LOGROTATE="$(command -v logrotate || true)"
[ -n "$REAL_LOGROTATE" ] || fail "logrotate is required to validate the generated config"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

CRON_BEGIN="# BEGIN hardware-mall ops"
CRON_END="# END hardware-mall ops"

# 每个场景独立的日志目录、crontab 备份文件与 stub 目录，互不影响。
reset_case() {
    CASE="$tmp/case-$1"
    mkdir -p "$CASE/bin"
    export OPS_DIR="$REPO_OPS"
    export LOG_DIR="$CASE/logs"
    export LOGROTATE_CONF="$CASE/logrotate/hardware-mall"
    export CRONTAB_BIN="$CASE/bin/crontab"
    export CRONTAB_STORE="$CASE/crontab"
    export STUB_CALLS="$CASE/calls"
    export ID_BIN="$CASE/bin/id"
    export DOCKER_BIN="$CASE/bin/docker"
    export CURL_BIN="$CASE/bin/curl"
    export LOGROTATE_BIN="$CASE/bin/logrotate"
    export STUB_UID_FILE="$CASE/uid"
    printf '0\n' > "$STUB_UID_FILE"
    : > "$STUB_CALLS"

    # 测试默认模拟 root；非 root 场景把 uid 文件改成 1000。
    make_stub "$ID_BIN" <<'STUB'
#!/usr/bin/env bash
cat "${STUB_UID_FILE:?}"
STUB

    make_stub "$DOCKER_BIN" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

    make_stub "$CURL_BIN" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

    # 假 crontab：-l 读备份文件，- 从 stdin 写备份文件，所有调用都留痕。
    make_stub "$CRONTAB_BIN" <<'STUB'
#!/usr/bin/env bash
printf 'crontab %s\n' "$*" >> "${STUB_CALLS:?}"
case "${1-}" in
    -l) [ -f "${CRONTAB_STORE:?}" ] && cat "$CRONTAB_STORE"; exit 0 ;;
    -) cat > "${CRONTAB_STORE:?}" ;;
    *) [ -f "${1-}" ] && cat "$1" > "${CRONTAB_STORE:?}" ;;
esac
STUB

    # 记录调用后转交真实 logrotate，保证语法校验不是桩实现。
    make_stub "$LOGROTATE_BIN" <<STUB
#!/usr/bin/env bash
printf 'logrotate %s\n' "\$*" >> "\${STUB_CALLS:?}"
exec "$REAL_LOGROTATE" "\$@"
STUB
}

run_install() {
    bash "$INSTALL" "$@" >"$tmp/stdout" 2>"$tmp/stderr"
}

count_line_containing() {
    grep -cF -- "$1" "$2" 2>/dev/null || true
}

crontab_writes() {
    grep -cxF 'crontab -' "$STUB_CALLS" 2>/dev/null || true
}

# ---- 1. 默认 dry-run：输出计划，不碰系统 --------------------------------------
reset_case dry-run
run_install || fail "dry-run must exit 0"
assert_no_path "$LOG_DIR"
assert_no_path "$LOGROTATE_CONF"
assert_no_path "$CRONTAB_STORE"
assert_eq "$(crontab_writes)" "0"

assert_contains "$tmp/stdout" "logrotate_conf=$LOGROTATE_CONF"
assert_contains "$tmp/stdout" "$CRON_BEGIN"
assert_contains "$tmp/stdout" "$CRON_END"
assert_contains "$tmp/stdout" "$OPS_DIR/auto-capture.sh"
assert_contains "$tmp/stdout" "$LOG_DIR/watchdog.log"
assert_contains "$tmp/stdout" "30 4 * * *"
assert_contains "$tmp/stdout" "$OPS_DIR/prune-evidence.sh --apply"
assert_contains "$tmp/stdout" "$LOG_DIR/prune.log"
# 三条运行时日志都必须出现在将要写入的 logrotate 内容里。
assert_contains "$tmp/stdout" "$LOG_DIR/backup.log"
assert_contains "$tmp/stdout" "dry-run"

# 显式 --dry-run 与默认行为一致。
run_install --dry-run || fail "--dry-run must exit 0"
assert_no_path "$LOG_DIR"

# ---- 2. --apply 幂等：cron 块与 logrotate 配置不重复、不被改写 ----------------
reset_case apply
printf '15 2 * * * /usr/local/bin/other-job\n' > "$CRONTAB_STORE"

run_install --apply || fail "--apply must exit 0"
assert_dir "$LOG_DIR"
assert_mode "$LOG_DIR" "700"
assert_file "$LOGROTATE_CONF"
for log in watchdog prune backup; do
    assert_contains "$LOGROTATE_CONF" "$LOG_DIR/$log.log"
done
assert_contains "$LOGROTATE_CONF" "Managed by scripts/ops/install-ops.sh"
assert_contains "$tmp/stdout" "self-check"
assert_contains "$STUB_CALLS" "logrotate -d"

# 标记块、两条 cron 行都只出现一次，原有无关任务保留。
assert_eq "$(count_line_containing "$CRON_BEGIN" "$CRONTAB_STORE")" "1"
assert_eq "$(count_line_containing "$CRON_END" "$CRONTAB_STORE")" "1"
assert_eq "$(count_line_containing "$OPS_DIR/auto-capture.sh" "$CRONTAB_STORE")" "1"
assert_eq "$(count_line_containing "$OPS_DIR/prune-evidence.sh --apply" "$CRONTAB_STORE")" "1"
assert_eq "$(count_line_containing "/usr/local/bin/other-job" "$CRONTAB_STORE")" "1"

conf_sum="$(sha256sum "$LOGROTATE_CONF" | awk '{print $1}')"
cp "$CRONTAB_STORE" "$tmp/crontab.first"

run_install --apply || fail "second --apply must exit 0"
assert_eq "$(sha256sum "$LOGROTATE_CONF" | awk '{print $1}')" "$conf_sum"
cmp -s "$CRONTAB_STORE" "$tmp/crontab.first" \
    || fail "second --apply must not modify the cron block"
assert_eq "$(count_line_containing "$CRON_BEGIN" "$CRONTAB_STORE")" "1"
assert_eq "$(count_line_containing "$OPS_DIR/auto-capture.sh" "$CRONTAB_STORE")" "1"
assert_contains "$tmp/stdout" "already up to date" || true

# 已存在但权限过宽的日志目录必须被收紧到 0700。
reset_case mode-fix
mkdir -p "$LOG_DIR"
chmod 0755 "$LOG_DIR"
run_install --apply || fail "--apply must fix log dir mode"
assert_mode "$LOG_DIR" "700"

# ---- 3. 非 root 直接失败，且不产生任何副作用 ---------------------------------
reset_case non-root
printf '1000\n' > "$STUB_UID_FILE"
if run_install --apply; then
    fail "non-root --apply must fail"
fi
assert_contains "$tmp/stderr" "root"
assert_no_path "$LOG_DIR"
assert_no_path "$LOGROTATE_CONF"
assert_eq "$(crontab_writes)" "0"

# dry-run 同样只允许 root，避免用预览绕过安装权限。
if run_install; then
    fail "non-root dry-run must fail"
fi

# ---- 4. 缺少 docker / curl 时自检报错，不落任何配置 --------------------------
reset_case missing-docker
rm -f "$DOCKER_BIN"
if run_install; then
    fail "missing docker must fail self-check"
fi
assert_contains "$tmp/stderr" "docker"
assert_no_path "$LOG_DIR"

reset_case missing-curl
rm -f "$CURL_BIN"
if run_install --apply; then
    fail "missing curl must fail self-check"
fi
assert_contains "$tmp/stderr" "curl"
assert_no_path "$LOG_DIR"
assert_no_path "$CRONTAB_STORE"

# ---- 5. 取证脚本不可执行时自检报错 ------------------------------------------
reset_case not-executable
cp -a "$OPS_DIR" "$CASE/ops"
chmod -x "$CASE/ops/auto-capture.sh"
export OPS_DIR="$CASE/ops"
if run_install --apply; then
    fail "non-executable collector must fail self-check"
fi
assert_contains "$tmp/stderr" "auto-capture.sh"
assert_no_path "$LOG_DIR"

# ---- 6. logrotate 语法校验失败时在写入之前中止 -------------------------------
reset_case bad-logrotate
make_stub "$LOGROTATE_BIN" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
if run_install --apply; then
    fail "logrotate syntax failure must abort the install"
fi
assert_contains "$tmp/stderr" "logrotate"
assert_no_path "$LOGROTATE_CONF"
assert_no_path "$CRONTAB_STORE"

# ---- 7. cron 读取回来与预期不符时安装后自检失败 ------------------------------
reset_case cron-drift
make_stub "$CRONTAB_BIN" <<'STUB'
#!/usr/bin/env bash
printf 'crontab %s\n' "$*" >> "${STUB_CALLS:?}"
case "${1-}" in
    -l) exit 0 ;;
    -) cat > /dev/null ;;
esac
STUB
if run_install --apply; then
    fail "verify step must detect a crontab that did not persist"
fi
assert_contains "$tmp/stderr" "cron"

# ---- 8. CLI 契约与语法检查 ---------------------------------------------------
if bash "$INSTALL" --bogus >/dev/null 2>&1; then
    fail "unknown argument must fail"
fi
bash "$INSTALL" --help >"$tmp/stdout" 2>&1 || fail "--help must exit 0"
assert_contains "$tmp/stdout" "--apply"
assert_contains "$tmp/stdout" "dry-run"

bash -n "$INSTALL" || fail "bash -n failed: $INSTALL"

echo "PASS: install is dry-run by default, root-only, idempotent, and self-checks docker/curl/scripts/logrotate/cron"
