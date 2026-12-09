#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

export INCIDENT_ROOT="$tmp/incidents"
# 让第一次契约测试完全不碰真实系统工具。
export DOCKER_BIN="$tmp/no-docker"
export JOURNALCTL_BIN="$tmp/no-journalctl"
export MYSQL_BIN="$tmp/no-mysql"
export REDIS_CLI_BIN="$tmp/no-redis-cli"
export SS_BIN="$tmp/no-ss"
export CONNTRACK_BIN="$tmp/no-conntrack"
export ENV_FILE="$tmp/no-env"
export APP_LOG_DIR="$tmp/no-app-logs"
export SAR_DIR="$tmp/no-sar"
export RELEASE_TAG="test-release-sha"
export IMAGE_TAGS="hw-backend:test,hw-admin:test"

bash "$OPS_DIR/manual-capture.sh" \
    --since "2026-12-09 10:00:00" \
    --until "2026-12-09 11:00:00" \
    >"$tmp/stdout" 2>"$tmp/stderr"

mapfile -t packs < <(find "$INCIDENT_ROOT" -maxdepth 1 -mindepth 1 -type d -name '*-manual' | sort)
[ "${#packs[@]}" -eq 1 ] || fail "expected exactly one manual pack, got ${#packs[@]}"
pack="${packs[0]}"

assert_mode "$INCIDENT_ROOT" 700
assert_mode "$pack" 700
for dir in host containers app db cache network; do
    assert_dir "$pack/$dir"
    assert_mode "$pack/$dir" 700
done
assert_file "$pack/MANIFEST.txt"
assert_file "$pack/notes.md"
assert_file "$pack/missing.txt"
assert_mode "$pack/MANIFEST.txt" 600
assert_mode "$pack/notes.md" 600
assert_mode "$pack/missing.txt" 600
assert_symlink_to "$INCIDENT_ROOT/latest" "$(basename "$pack")"

# canonical 默认根目录与禁止路径由共享契约固定，脚本不得写 /root 或 /tmp。
# shellcheck disable=SC1091
. "$OPS_DIR/lib/incident-common.sh"
assert_eq "$INCIDENT_DEFAULT_ROOT" "/var/log/hardware-mall/incidents"
if grep -nE '/root/|/tmp/' "$OPS_DIR/manual-capture.sh" "$OPS_DIR/lib/incident-common.sh" >/dev/null; then
    fail "manual capture must not hardcode /root or /tmp"
fi

# 缺失的采集源必须在 missing.txt 与 MANIFEST 中写明原因。
assert_contains "$pack/missing.txt" "journal:"
assert_contains "$pack/missing.txt" "sar:"
assert_contains "$pack/missing.txt" "mysql:"
assert_contains "$pack/missing.txt" "docker:"
assert_contains "$pack/MANIFEST.txt" "missing:"
grep -Eq '^  - journal: .+' "$pack/MANIFEST.txt" || fail "MANIFEST journal missing reason"
grep -Eq '^  - sar: .+' "$pack/MANIFEST.txt" || fail "MANIFEST sar missing reason"
grep -Eq '^  - mysql: .+' "$pack/MANIFEST.txt" || fail "MANIFEST mysql missing reason"
grep -Eq '^  - docker: .+' "$pack/MANIFEST.txt" || fail "MANIFEST docker missing reason"

# notes.md 必须是可填写的复盘骨架，不是空文件。
assert_contains "$pack/notes.md" "## 时间线"
assert_contains "$pack/notes.md" "## 根因"
assert_contains "$pack/notes.md" "## 验证"

# MANIFEST 必填字段与取值。
for key in incident_id trigger detected_at collected_at window_start window_end \
    window hostname kernel release_tag image_tags collector_role collector_path \
    collector_sha256 sensitive_warning; do
    grep -Eq "^${key}: .+" "$pack/MANIFEST.txt" || fail "MANIFEST missing key: $key"
done
assert_contains "$pack/MANIFEST.txt" "incident_id: $(basename "$pack")"
assert_contains "$pack/MANIFEST.txt" "trigger: manual"
assert_contains "$pack/MANIFEST.txt" "release_tag: test-release-sha"
assert_contains "$pack/MANIFEST.txt" "image_tags: hw-backend:test,hw-admin:test"
assert_contains "$pack/MANIFEST.txt" "sensitive_warning:"
assert_contains "$pack/MANIFEST.txt" "included:"
assert_contains "$pack/MANIFEST.txt" "truncated:"
sha="$(sed -n 's/^collector_sha256: //p' "$pack/MANIFEST.txt")"
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || fail "collector_sha256 is not a sha256: $sha"

# 第二次采集必须把 latest 改指新包，而不是保留旧包。
INCIDENT_TS="20991231-235959" bash "$OPS_DIR/manual-capture.sh" \
    --since "2026-12-09 10:00:00" --until "2026-12-09 11:00:00" \
    >/dev/null 2>>"$tmp/stderr"
assert_dir "$INCIDENT_ROOT/20991231-235959-manual"
assert_symlink_to "$INCIDENT_ROOT/latest" "20991231-235959-manual"

echo "PASS: manual capture creates the canonical pack and latest"
