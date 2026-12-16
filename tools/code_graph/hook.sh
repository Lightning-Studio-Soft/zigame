#!/bin/sh
# PostToolUse hook: after a sed, grep or cat of our code that tools/graph
# answers, one line names the query, once a kind for each agent. It never
# blocks and never builds: without a built binary it says nothing.
# docs/TESTING.md -> "Finding code: tools/graph" says how to turn it on.
root=$(cd "$(dirname "$0")/../.." 2>/dev/null && pwd) || exit 0
{ read -r bin < "$root/.zig-cache/graph/tool"; } 2>/dev/null || exit 0
[ -x "$bin" ] || exit 0
line=$("$bin" --root "$root" hook 2>/dev/null) || exit 0
[ -n "$line" ] && printf '%s\n' "$line"
exit 0
