#!/usr/bin/env bash
# Tests for tools/ci/own_tests.sh, which names the tests a change adds or edits. CI runs it before
# it trusts the script; run it locally after you change the script:
#
#   bash tools/ci/own_tests_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
script="$PWD/tools/ci/own_tests.sh"

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch" || exit 2
# The machine's own git settings don't reach this repository.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q .
commit() { git add -A . && git -c user.name=test -c user.email=test@example.invalid commit -q -m step; }

# expect <name> <names, one a line, "" for none> [arguments]: what the script says of the last commit.
expect() {
    local name="$1" want="$2" got
    shift 2
    got="$(git diff -M -U0 HEAD^1 HEAD -- 'src/*.zig' | bash "$script" "$@" 2> "$scratch/.git/stderr")"
    if [ "$got" = "$want" ]; then
        passed=$((passed + 1))
    else
        printf 'FAIL %s\n  wanted:\n%s\n  got:\n%s\n' "$name" "$want" "$got"
        failed=$((failed + 1))
    fi
}

mkdir -p src/gpu tools
cat > src/gpu/light_tests.zig <<'EOF'
const std = @import("std");

test "light: one" {
    try one();
}

test "light: two" {
    const text =
        \\test "not a test" {
        \\}
    ;
    try two(text);
}

fn two(text: []const u8) !void {
    _ = text;
}

test {
    _ = two;
}

test "light: three" {
    try three();
    try three();
}
EOF
echo 'test "a tool" {' > tools/tool_tests.zig
commit

# A new test, below the others, and an edited one: the new one first.
sed -i 's/try one();/try one(1);/' src/gpu/light_tests.zig
printf '\ntest "light: \\"four\\" {4} \\\\ 5" {\n    try four();\n}\n' >> src/gpu/light_tests.zig
printf 'test "at the root" {}\n' > src/root_tests.zig
echo '}' >> tools/tool_tests.zig
commit
expect "a new test comes before an edited one, by the name the runner gives it" 'gpu.light_tests.test.light: "four" {4} \ 5
root_tests.test.at the root
gpu.light_tests.test.light: one'

expect "of too many the first are named" 'gpu.light_tests.test.light: "four" {4} \ 5' 1
if grep -qF '3 tests are new or changed: the first 1 of them run before all others' "$scratch/.git/stderr"; then
    passed=$((passed + 1))
else
    echo "FAIL a list that is cut says so"
    failed=$((failed + 1))
fi

# What lies between tests is no test's, and a line of a string that looks like one is its test's.
sed -i -e 's/    _ = text;/    _ = text.len;/' -e 's/    _ = two;/    _ = \&two;/' src/gpu/light_tests.zig
commit
expect "a helper and an unnamed block are no test" ''
sed -i 's/"not a test"/"no test"/' src/gpu/light_tests.zig
commit
expect "a line in a test's string is its test's" 'gpu.light_tests.test.light: two'

# Lines taken out: from the middle of a test, and a whole test with the lines around it.
sed -i '0,/^    try three();$/{/^    try three();$/d}' src/gpu/light_tests.zig
commit
expect "a test a line went out of is edited" 'gpu.light_tests.test.light: three'
sed -i '/^test "light: one" {$/,/^}$/d' src/gpu/light_tests.zig
commit
expect "a test taken out leaves its neighbours as they were" ''
# Straight after a test's last line, and straight before a test's first.
printf 'test "tight" {\n}\nconst a = 1;\ntest "next" {\n}\n' > src/tight_tests.zig
commit
sed -i '/^const a = 1;$/d' src/tight_tests.zig
commit
expect "a line taken out between two tests is neither's" ''

# A line that starts with `++ ` shows in the diff as a header does, and more of the file follows.
sed -i 's|^    try two(text);$|++ b/src/other.zig|' src/gpu/light_tests.zig
printf '\ntest "light: five" {\n    try five();\n}\n' >> src/gpu/light_tests.zig
commit
expect "a changed line that looks like a header is none" 'gpu.light_tests.test.light: five
gpu.light_tests.test.light: two'

# A moved file's tests are the same tests; a file that is gone has none.
git mv src/gpu/light_tests.zig src/gpu/lamp_tests.zig
git rm -q src/root_tests.zig
commit
expect "a file that moved whole and one that is gone name none" ''

# Another system's line ends.
printf 'test "ends" {\r\n    try ends();\r\n}\r\n' > src/crlf_tests.zig
commit
expect "a line's carriage return is no part of a name" 'crlf_tests.test.ends'

echo "tools/ci/own_tests_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
