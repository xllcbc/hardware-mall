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

bash "$OPS_DIR/manual-capture.sh" >"$tmp/stdout" 2>"$tmp/stderr"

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
assert_symlink_to "$INCIDENT_ROOT/latest" "$(basename "$pack")"

echo "PASS: manual capture creates the canonical pack and latest"
