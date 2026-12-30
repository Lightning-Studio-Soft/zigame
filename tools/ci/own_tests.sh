#!/usr/bin/env bash
# The tests a change adds or edits, by the names the test runner gives them, one a line, the added
# ones first: what `-Dtest-own` runs before all others (docs/TESTING.md -> "CI").
#
#   git diff -M -U0 <before> <after> -- 'src/*.zig' | bash tools/ci/own_tests.sh [most, default 300]
#
# It reads the diff, and the files as they are now from the folder it runs in. A test is its
# `test "..." {` line to the next `}` at the start of a line, which is how `zig fmt` writes one. An
# unnamed `test {` block has no name of its own and is left out.
set -euo pipefail

most="${1:-300}"

awk '
    # Every test of `path` that a changed run of lines touches. A run of none is where lines went
    # out: between line `from` and the next.
    function names(    n, line, name, start, i, hit, added) {
        if (path == "" || runs == 0) return
        n = 0; name = ""
        while ((getline line < path) > 0) {
            n++
            if (line ~ /^test "/) {
                start = n
                name = line
                sub(/^test "/, "", name)
                if (!sub(/" \{$/, "", name)) sub(/" \{.*$/, "", name)
            }
            if (name == "" || (line !~ /^\}/ && line !~ /^test ".*\}$/)) continue
            hit = 0; added = 0
            for (i = 1; i <= runs; i++) {
                if (many[i] == 0 ? (start <= from[i] && from[i] < n) : (start < from[i] + many[i] && from[i] <= n)) hit = 1
                if (from[i] <= start && start < from[i] + many[i]) added = 1
            }
            if (hit) {
                gsub(/\\"/, "\"", name)
                gsub(/\\\\/, "\\", name)
                print (added ? 1 : 2) "\t" space ".test." name
            }
            name = ""
        }
        close(path)
    }
    # The lines of a hunk are not read: one may look like a header.
    skip > 0 && !/^\\/ { skip--; next }
    /^\+\+\+ / {
        names()
        runs = 0
        path = substr($0, 5)
        sub(/\t$/, "", path)
        if (path !~ /^b\/src\/.*\.zig$/) { path = ""; next }
        path = substr(path, 3)
        space = substr(path, 5, length(path) - 8)
        gsub("/", ".", space)
        next
    }
    /^@@ / {
        split($2, was, ","); split(substr($3, 2), is, ",")
        runs++
        from[runs] = is[1] + 0
        many[runs] = $3 ~ /,/ ? is[2] + 0 : 1
        skip = many[runs] + ($2 ~ /,/ ? was[2] + 0 : 1)
    }
    END { names() }
' | sort -s -k1,1 | cut -f2- | {
    count=0
    while IFS= read -r name; do
        count=$((count + 1))
        [ "$count" -gt "$most" ] || printf '%s\n' "$name"
    done
    if [ "$count" -gt "$most" ]; then echo "$count tests are new or changed: the first $most of them run before all others" >&2; fi
}
