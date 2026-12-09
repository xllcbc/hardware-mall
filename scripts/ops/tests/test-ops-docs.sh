#!/usr/bin/env bash
# 运维文档契约：docs/ops 入口、复盘模板、旧复盘迁移、ADR-0012、发布边界。
#
# 只断言文档的外部契约（文件存在、必填术语与字段、链接可达），不检查排版细节。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
. "$HERE/lib/test-helpers.sh"

DOCS_DIR="$REPO_ROOT/docs"
OPS_DOC="$DOCS_DIR/ops/README.md"
TEMPLATE="$DOCS_DIR/ops/事故复盘模板.md"

# ---- docs/ops/README.md 是唯一入口 ------------------------------------------

assert_file "$OPS_DOC"

# 四类术语必须分开，不能再用“日志”统称。
for term in 运行时日志 事故证据包 运维脚本 运维文档; do
    assert_contains "$OPS_DOC" "$term"
done

# 目录契约：唯一根目录、事故 ID 格式、latest 软链。
assert_contains "$OPS_DOC" "/var/log/hardware-mall/incidents/"
assert_contains "$OPS_DOC" "YYYYMMDD-HHMMSS"
assert_contains "$OPS_DOC" "-auto"
assert_contains "$OPS_DOC" "-manual"
assert_contains "$OPS_DOC" "latest"
grep -Eq '禁止.*/root.*/tmp' "$OPS_DOC" \
    || fail "/root and /tmp must be explicitly forbidden in $OPS_DOC"

# MANIFEST 必填字段与缺失/截断段落。
for key in incident_id trigger detected_at collected_at window_start window_end \
    window hostname kernel release_tag image_tags collector_role collector_path \
    collector_sha256 sensitive_warning; do
    assert_contains "$OPS_DOC" "$key"
done
assert_contains "$OPS_DOC" "missing.txt"

# 保留策略与权限边界。
assert_contains "$OPS_DOC" "30 天"
assert_contains "$OPS_DOC" "1 GB"
assert_contains "$OPS_DOC" "--apply"
assert_contains "$OPS_DOC" "04:30"
assert_contains "$OPS_DOC" "prune.log"
assert_contains "$OPS_DOC" "0700"

# 出事前 10 分钟清单，以及能到达所有运维资料。
assert_contains "$OPS_DOC" "前 10 分钟"
assert_contains "$OPS_DOC" "manual-capture.sh"
assert_contains "$OPS_DOC" "auto-capture.sh"
assert_contains "$OPS_DOC" "prune-evidence.sh"
assert_contains "$OPS_DOC" "install-ops.sh"
assert_contains "$OPS_DOC" "事故复盘模板.md"
assert_contains "$OPS_DOC" "磁盘IO限速事件复盘"

# ---- 复盘模板 ----------------------------------------------------------------

assert_file "$TEMPLATE"
for section in 摘要 时间线 证据 已排除假设 根因 行动项 验证; do
    assert_contains "$TEMPLATE" "## $section"
done

# ---- 旧复盘迁移 --------------------------------------------------------------

assert_no_path "$DOCS_DIR/运维-磁盘IO限速事件复盘.md"
moved_postmortem="$(find "$DOCS_DIR/ops" -maxdepth 1 -type f \
    -name '*磁盘IO限速事件复盘*.md' -print -quit)"
[ -n "$moved_postmortem" ] || fail "moved postmortem not found under docs/ops"

if grep -rn --include='*.md' --include='*.sh' --include='*.yml' \
    --include='*.yaml' --exclude-dir=.git --exclude-dir=.sandcastle \
    --exclude-dir=node_modules --exclude=test-ops-docs.sh \
    'docs/运维-磁盘IO限速事件复盘.md' "$REPO_ROOT"; then
    fail "old postmortem path is still referenced"
fi

# ---- 全仓 Markdown 本地链接可达 ----------------------------------------------

check_markdown_links() {
    local file target
    while IFS= read -r -d '' file; do
        while IFS= read -r target; do
            case "$target" in
                ''|'#'*|http://*|https://*|mailto:*) continue ;;
            esac
            target="${target%%#*}"
            [ -n "$target" ] || continue
            if [ -e "$(dirname "$file")/$target" ] || [ -e "$REPO_ROOT/$target" ]; then
                continue
            fi
            fail "broken link in ${file#"$REPO_ROOT"/}: $target"
        done < <(grep -oE '\]\([^)[:space:]]+\)' "$file" \
            | sed -e 's/^](//' -e 's/)$//' || true)
    done < <(
        find "$DOCS_DIR" -type f -name '*.md' -print0
        find "$REPO_ROOT" -maxdepth 1 -type f -name '*.md' -print0
    )
}

check_markdown_links

# ---- ADR-0012：接受项与被否决项 ----------------------------------------------

adr="$(find "$DOCS_DIR/adr" -maxdepth 1 -type f -name '0012-*.md' -print -quit)"
[ -n "$adr" ] || fail "ADR-0012 not found under docs/adr"
assert_contains "$adr" "ADR-0012"
assert_contains "$adr" "Accepted"
assert_contains "$adr" "被否决"
assert_contains "$adr" "/root"
assert_contains "$adr" "release kit"
assert_contains "$adr" "bind mount"
assert_contains "$adr" "docs/ops"

# ---- 发布边界：脚本上线，文档不上服务器 --------------------------------------

DEPLOY_WORKFLOW="$REPO_ROOT/.github/workflows/backend-admin-deploy.yml"
assert_file "$DEPLOY_WORKFLOW"
assert_contains "$DEPLOY_WORKFLOW" "scripts/ops"
assert_not_contains "$DEPLOY_WORKFLOW" "docs/"

assert_dir "$DOCS_DIR/ops"
if git -C "$REPO_ROOT" check-ignore -q docs/ops/README.md; then
    fail "docs/ops must stay in the repository, not gitignored"
fi

echo "PASS: ops docs cover terms, layout, manifest, retention, template, ADR and links"
