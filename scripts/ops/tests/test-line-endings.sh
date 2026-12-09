#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OPS_DIR="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/test-helpers.sh"

# Linux 上 `bash\r` 会直接报错；所有 ops shell 文件必须只用 LF。
if grep -rIl $'\r' "$OPS_DIR" --include='*.sh'; then
    fail "ops scripts must use LF line endings"
fi

for entry in "$OPS_DIR/manual-capture.sh" "$OPS_DIR/auto-capture.sh" \
    "$OPS_DIR/prune-evidence.sh" "$OPS_DIR/install-ops.sh" \
    "$OPS_DIR/lib/incident-common.sh" "$OPS_DIR/lib/incident-sources.sh"; do
    assert_file "$entry"
done

# 所有 ops shell 文件必须通过 bash -n。
while IFS= read -r -d '' file; do
    bash -n "$file" || fail "bash -n failed: $file"
done < <(find "$OPS_DIR" -type f -name '*.sh' -print0)

echo "PASS: ops scripts use LF line endings and pass bash -n"
