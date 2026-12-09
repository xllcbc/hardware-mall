#!/usr/bin/env bash
# 运维脚本契约测试的共享断言与 stub 工具。
# 只被 tests/*.sh source，自身不是测试文件。

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

note() {
    printf '  - %s\n' "$*"
}

mktemp_dir() {
    mktemp -d "${TMPDIR:-/tmp}/hardware-mall-ops-test.XXXXXX"
}

assert_file() {
    [ -f "$1" ] || fail "expected file: $1"
}

assert_dir() {
    [ -d "$1" ] || fail "expected directory: $1"
}

assert_nonempty() {
    [ -s "$1" ] || fail "expected non-empty file: $1"
}

assert_eq() {
    [ "$1" = "$2" ] || fail "expected '$1' to equal '$2'"
}

assert_contains() {
    local file="$1" needle="$2"
    grep -Fq -- "$needle" "$file" || fail "expected '$needle' in $file"
}

assert_not_contains() {
    local file="$1" needle="$2"
    ! grep -Fq -- "$needle" "$file" || fail "did not expect '$needle' in $file"
}

assert_mode() {
    local path="$1" expected="$2" actual
    actual="$(stat -c '%a' "$path")"
    [ "$actual" = "$expected" ] || fail "expected mode $expected on $path, got $actual"
}

assert_symlink_to() {
    local link="$1" expected="$2" actual
    [ -L "$link" ] || fail "expected symlink: $link"
    actual="$(readlink "$link")"
    [ "$actual" = "$expected" ] || fail "expected $link -> $expected, got $actual"
}

assert_no_path() {
    [ ! -e "$1" ] || fail "did not expect path to exist: $1"
}

# make_stub <path> <<'STUB' ... STUB
make_stub() {
    local path="$1"
    mkdir -p "$(dirname "$path")"
    cat > "$path"
    chmod +x "$path"
}

# stub 命令把每次调用的参数追加到 $STUB_CALLS，供行为断言使用。
make_recording_stub() {
    local path="$1" name="$2"
    make_stub "$path" <<STUB
#!/usr/bin/env bash
printf '%s %s\n' "$name" "\$*" >> "\${STUB_CALLS:?}"
exit 0
STUB
}
