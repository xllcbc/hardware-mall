#!/usr/bin/env bash
# 证据保留与清理的对外契约：dry-run、删除顺序、30 天/1GB 双条件、
# latest 保护与重指、prune.log 记录。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

PRUNE="$OPS_DIR/prune-evidence.sh"

tmp="$(mktemp_dir)"
trap 'rm -rf "$tmp"' EXIT

# 每个场景使用独立的证据根目录与日志文件，互不影响。
reset_case() {
    CASE="$tmp/case-$1"
    export INCIDENT_ROOT="$CASE/incidents"
    export PRUNE_LOG="$CASE/prune.log"
    export PRUNE_MAX_BYTES=1073741824
    export PRUNE_RETENTION_DAYS=30
    mkdir -p "$INCIDENT_ROOT"
}

# make_pack <name> <size-bytes> <age-days> [nested-lines]
# 用固定大小和旧 mtime 构造假包；mtime 是排序与超龄判定的唯一依据。
make_pack() {
    local name="$1" size="$2" age_days="$3" pack="$INCIDENT_ROOT/$1" file
    mkdir -p "$pack/host"
    head -c "$size" /dev/zero > "$pack/host/system.txt"
    # 额外嵌套目录，确认总量统计覆盖整个包而不是只看根目录。
    mkdir -p "$pack/app"
    head -c 1024 /dev/zero > "$pack/app/meta.txt"
    while IFS= read -r -d '' file; do
        touch -d "$age_days days ago" "$file"
    done < <(find "$pack" -print0)
    touch -d "$age_days days ago" "$pack"
}

set_latest() {
    ln -sfn "$1" "$INCIDENT_ROOT/latest"
}

latest_target() {
    readlink "$INCIDENT_ROOT/latest" 2>/dev/null || true
}

# 删除决策的先后顺序：dry-run 与 apply 输出必须是同一份顺序。
plan_order() {
    grep -E '^(would delete|deleted): ' "$1" | sed -E 's/^(would delete|deleted): //'
}

run_prune() {
    bash "$PRUNE" "$@" >"$tmp/stdout" 2>"$tmp/stderr"
}

# ---- 1. 默认 dry-run：不删除任何目录，只列出 would delete --------------------
reset_case dry-run
make_pack 20240101-000000-auto 2048 40
make_pack 20240102-000000-auto 2048 39
make_pack 20240103-000000-manual 2048 38
set_latest 20240103-000000-manual

run_prune
assert_eq "$(latest_target)" "20240103-000000-manual"
for name in 20240101-000000-auto 20240102-000000-auto; do
    assert_dir "$INCIDENT_ROOT/$name"
    assert_contains "$tmp/stdout" "would delete: $name"
done
# latest 指向的包在 dry-run 中只提示保留，不进入删除计划。
assert_dir "$INCIDENT_ROOT/20240103-000000-manual"
assert_contains "$tmp/stdout" "kept latest: 20240103-000000-manual"
assert_not_contains "$tmp/stdout" "would delete: 20240103-000000-manual"
assert_not_contains "$tmp/stdout" "deleted: "
# 未显式传 --apply 时绝不能写清理日志（无删除发生）。
assert_no_path "$PRUNE_LOG"

# 显式 --dry-run 与默认行为一致。
run_prune --dry-run
for name in 20240101-000000-auto 20240102-000000-auto 20240103-000000-manual; do
    assert_dir "$INCIDENT_ROOT/$name"
done

# ---- 2. --apply 先删 auto 再删 manual，各自从旧到新 --------------------------
reset_case order
make_pack 20240101-000000-manual 2048 45
make_pack 20240102-000000-auto 2048 44
make_pack 20240103-000000-manual 2048 43
make_pack 20240104-000000-auto 2048 42
make_pack 20240105-000000-auto 2048 41
set_latest 20240105-000000-auto

run_prune --apply
mapfile -t order < <(plan_order "$tmp/stdout")
expected="20240102-000000-auto 20240104-000000-auto 20240101-000000-manual 20240103-000000-manual"
assert_eq "${order[*]}" "$expected"
for name in 20240102-000000-auto 20240104-000000-auto \
    20240101-000000-manual 20240103-000000-manual; do
    assert_no_path "$INCIDENT_ROOT/$name"
done
# latest 指向的包永远保留。
assert_dir "$INCIDENT_ROOT/20240105-000000-auto"
assert_eq "$(latest_target)" "20240105-000000-auto"

# 删除记录写入 prune.log。
assert_file "$PRUNE_LOG"
assert_contains "$PRUNE_LOG" "deleted 20240102-000000-auto"
assert_contains "$PRUNE_LOG" "deleted 20240103-000000-manual"

# 重复 --apply 幂等：没有可删的包，不能报错。
run_prune --apply
assert_contains "$tmp/stdout" "nothing to delete"
assert_dir "$INCIDENT_ROOT/20240105-000000-auto"

# ---- 3. 超龄（30 天）与超量（1GB 阈值可覆盖）两个条件都生效 ------------------
reset_case age
make_pack 20240101-000000-auto 2048 40   # 超龄
make_pack 20240102-000000-auto 2048 10   # 未超龄
set_latest 20240102-000000-auto
run_prune --apply
assert_no_path "$INCIDENT_ROOT/20240101-000000-auto"
assert_dir "$INCIDENT_ROOT/20240102-000000-auto"

# 30 天默认边界：31 天前删除，29 天前保留。
reset_case age-boundary
make_pack 20240101-000000-auto 2048 31
make_pack 20240102-000000-auto 2048 29
set_latest 20240102-000000-auto
run_prune --apply
assert_no_path "$INCIDENT_ROOT/20240101-000000-auto"
assert_dir "$INCIDENT_ROOT/20240102-000000-auto"

# 保留天数可用 PRUNE_RETENTION_DAYS 覆盖。
reset_case age-override
make_pack 20240101-000000-auto 2048 3
make_pack 20240102-000000-auto 2048 1
set_latest 20240102-000000-auto
PRUNE_RETENTION_DAYS=2 bash "$PRUNE" --apply >"$tmp/stdout" 2>"$tmp/stderr"
assert_no_path "$INCIDENT_ROOT/20240101-000000-auto"
assert_dir "$INCIDENT_ROOT/20240102-000000-auto"

# 容量阈值：三个各约 600KB 的未超龄包，上限 1MB，只能保留一个。
reset_case quota
make_pack 20240101-000000-auto 614400 3
make_pack 20240102-000000-auto 614400 2
make_pack 20240103-000000-auto 614400 1
set_latest 20240103-000000-auto
PRUNE_MAX_BYTES=1048576 bash "$PRUNE" --apply >"$tmp/stdout" 2>"$tmp/stderr"
assert_no_path "$INCIDENT_ROOT/20240101-000000-auto"
assert_no_path "$INCIDENT_ROOT/20240102-000000-auto"
assert_dir "$INCIDENT_ROOT/20240103-000000-auto"
# 总量按整个包累计（含嵌套文件）：每个假包 614400 + 1024 字节。
# 期望值直接来自测试夹具定义，不复用脚本的计算方式。
total="$(sed -n 's/^summary: total_bytes=\([0-9]*\) .*/\1/p' "$tmp/stdout")"
remaining="$(sed -n 's/^summary: .*remaining_bytes=\([0-9]*\) .*/\1/p' "$tmp/stdout")"
assert_eq "$total" "1846272"
assert_eq "$remaining" "615424"

# 容量刚好够时（上限 2MB）不因容量删除任何包。
reset_case quota-ok
make_pack 20240101-000000-auto 614400 3
make_pack 20240102-000000-auto 614400 2
set_latest 20240102-000000-auto
PRUNE_MAX_BYTES=2097152 bash "$PRUNE" --apply >"$tmp/stdout" 2>"$tmp/stderr"
assert_dir "$INCIDENT_ROOT/20240101-000000-auto"
assert_dir "$INCIDENT_ROOT/20240102-000000-auto"
assert_contains "$tmp/stdout" "nothing to delete"

# ---- 4. latest 指向的包永不删除 ---------------------------------------------
reset_case latest-protect
make_pack 20240101-000000-auto 4096 90   # 最旧且 latest 指向它
make_pack 20240102-000000-auto 4096 50
make_pack 20240103-000000-auto 4096 40
set_latest 20240101-000000-auto
# 同时触发超龄与超量：latest 目标仍然必须保留。
PRUNE_MAX_BYTES=1 bash "$PRUNE" --apply >"$tmp/stdout" 2>"$tmp/stderr"
assert_dir "$INCIDENT_ROOT/20240101-000000-auto"
assert_eq "$(latest_target)" "20240101-000000-auto"
assert_no_path "$INCIDENT_ROOT/20240102-000000-auto"
assert_no_path "$INCIDENT_ROOT/20240103-000000-auto"
assert_contains "$tmp/stdout" "kept latest: 20240101-000000-auto"

# latest 目标写成带尾随斜杠的形式时仍然受保护（不能因解析成空名字而误删）。
reset_case latest-trailing-slash
make_pack 20240101-000000-auto 4096 90
make_pack 20240102-000000-auto 4096 50
set_latest 20240101-000000-auto/
PRUNE_MAX_BYTES=1 bash "$PRUNE" --apply >"$tmp/stdout" 2>"$tmp/stderr"
assert_dir "$INCIDENT_ROOT/20240101-000000-auto"
assert_no_path "$INCIDENT_ROOT/20240102-000000-auto"

# ---- 5. latest 目标丢失后重指最新包 -----------------------------------------
reset_case repoint
make_pack 20240101-000000-auto 2048 5
make_pack 20240102-000000-auto 2048 2
set_latest 20231231-000000-auto        # 悬空软链
run_prune                             # dry-run 只说明将要重指，不修改
assert_eq "$(latest_target)" "20231231-000000-auto"
assert_contains "$tmp/stdout" "would repoint latest: 20231231-000000-auto -> 20240102-000000-auto"
run_prune --apply
assert_eq "$(latest_target)" "20240102-000000-auto"
assert_contains "$PRUNE_LOG" "latest -> 20240102-000000-auto"

# 没有任何包时，悬空的 latest 必须被清掉，避免 forever 指向不存在的目录。
reset_case repoint-empty
set_latest 20231231-000000-auto
run_prune --apply
assert_eq "$(latest_target)" ""
if [ -L "$INCIDENT_ROOT/latest" ]; then
    fail "dangling latest must be removed when no pack remains"
fi
assert_contains "$tmp/stdout" "nothing to delete"

# 删除 latest 之外的包后，latest 仍指向原包（不因清理而重指）。
reset_case repoint-after-prune
make_pack 20240101-000000-manual 2048 50
make_pack 20240102-000000-auto 2048 40
set_latest 20240102-000000-auto
run_prune --apply
assert_eq "$(latest_target)" "20240102-000000-auto"

# latest 完全缺失时也要恢复“最近一次”契约：dry-run 只提示，apply 才创建。
reset_case latest-missing
make_pack 20240101-000000-auto 2048 5
make_pack 20240102-000000-auto 2048 2
run_prune
assert_contains "$tmp/stdout" "would create latest: 20240102-000000-auto"
if [ -e "$INCIDENT_ROOT/latest" ] || [ -L "$INCIDENT_ROOT/latest" ]; then
    fail "dry-run must not create latest"
fi
run_prune --apply
assert_eq "$(latest_target)" "20240102-000000-auto"
assert_contains "$PRUNE_LOG" "latest -> 20240102-000000-auto"

# 仅因容量超限（未超龄）时也按“先 auto 后 manual、各自从旧到新”删除，
# 并保护 latest 指向的最旧 manual。
reset_case quota-order
make_pack 20240101-000000-manual 512000 5   # latest 指向；即便最旧也不删
make_pack 20240102-000000-auto 512000 4
make_pack 20240103-000000-auto 512000 3
make_pack 20240104-000000-manual 512000 2
make_pack 20240105-000000-manual 512000 1
set_latest 20240101-000000-manual
PRUNE_MAX_BYTES=100000 bash "$PRUNE" --apply >"$tmp/stdout" 2>"$tmp/stderr"
mapfile -t order < <(plan_order "$tmp/stdout")
expected="20240102-000000-auto 20240103-000000-auto 20240104-000000-manual 20240105-000000-manual"
assert_eq "${order[*]}" "$expected"
assert_dir "$INCIDENT_ROOT/20240101-000000-manual"
assert_eq "$(latest_target)" "20240101-000000-manual"
for name in 20240102-000000-auto 20240103-000000-auto \
    20240104-000000-manual 20240105-000000-manual; do
    assert_no_path "$INCIDENT_ROOT/$name"
done

# ---- 6. 非证据目录与文件不受影响 --------------------------------------------
reset_case ignore
make_pack 20240101-000000-auto 2048 40
mkdir -p "$INCIDENT_ROOT/evidence" "$INCIDENT_ROOT/20231201-000000"
printf 'x\n' > "$INCIDENT_ROOT/notes.txt"
run_prune --apply
assert_dir "$INCIDENT_ROOT/evidence"
assert_dir "$INCIDENT_ROOT/20231201-000000"
assert_file "$INCIDENT_ROOT/notes.txt"
assert_no_path "$INCIDENT_ROOT/20240101-000000-auto"

# ---- 7. CLI 契约 ------------------------------------------------------------
reset_case cli
# 默认值与共享契约一致，避免脚本与测试各写一份 30 天 / 1GB。
# shellcheck disable=SC1091
. "$OPS_DIR/lib/incident-common.sh"
assert_eq "$INCIDENT_PRUNE_RETENTION_DAYS" "30"
assert_eq "$INCIDENT_PRUNE_MAX_BYTES" "1073741824"
assert_eq "$INCIDENT_PRUNE_LOG_FILE" "/var/log/hardware-mall/prune.log"
if bash "$PRUNE" --bogus >/dev/null 2>&1; then
    fail "unknown argument must fail"
fi
bash "$PRUNE" --help >"$tmp/stdout" 2>&1 || fail "--help must exit 0"
assert_contains "$tmp/stdout" "--apply"
assert_contains "$tmp/stdout" "04:30"

# 所有 ops 脚本必须通过 bash -n（test-line-endings.sh 也覆盖）。
bash -n "$PRUNE" || fail "bash -n failed: $PRUNE"

echo "PASS: prune keeps dry-run default, deletes auto-then-manual, honours age+size and protects latest"
