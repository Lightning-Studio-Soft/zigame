#!/usr/bin/env bash
# Drive the REAL Claude Code CLI through the agent host and record the protocol.
# Every mode costs API money (about $0.25 a run here):
#
#   tools/agent_probe.sh                 # all four probes: chat approve question interrupt
#   tools/agent_probe.sh chat            # one probe
#   CLAUDE=/path/to/claude tools/agent_probe.sh approve
#
# Raw captures land in zig-out/agent-probe/<mode>.jsonl (stdout JSONL),
# <mode>.stderr.txt and <mode>.approve.jsonl (the approve tool's arguments).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

modes=("$@")
[[ ${#modes[@]} -gt 0 ]] || modes=(chat approve question interrupt)

claude_args=()
[[ -n "${CLAUDE:-}" ]] && claude_args=(--claude "$CLAUDE")

for mode in "${modes[@]}"; do
  echo "== agent-probe $mode"
  tools/zig build agent-probe -- "$mode" "${claude_args[@]}" --max-turns "${MAX_TURNS:-3}"
done
echo "captures: zig-out/agent-probe/"
