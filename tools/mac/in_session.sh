#!/bin/bash
# Run a command INSIDE the logged-in person's graphical session on a Mac, from a shell that is
# not in it (SSH): a one-shot LaunchAgent in gui/<uid>, at an app's priority
# (docs/TESTING.md). A process started over SSH has no window server
# and its window is never drawn; one started this way gets a real window, which macOS opens
# BEHIND the frontmost app (nothing is raised).
#
#   tools/mac/in_session.sh start <name> <log file> <command> [args...]
#   tools/mac/in_session.sh stop  <name>
#
# `start` prints the agent's label. The command's output goes to <log file>, with a final
# `exit=<code>` line. `stop` removes the agent (and ends the command if it is still running).
set -euo pipefail

action="${1:-}"; name="${2:-}"
[ -n "$action" ] && [ -n "$name" ] || { sed -n '2,13p' "$0"; exit 1; }
label="com.lightningstudiosoft.zigame.$name"
dir="${TMPDIR:-/tmp}/zigame-in-session"
plist="$dir/$label.plist"; runner="$dir/$label.sh"
domain="gui/$(id -u)"

case "$action" in
start)
    log="${3:?a log file}"; shift 3
    [ $# -gt 0 ] || { echo "in_session: no command" >&2; exit 1; }
    mkdir -p "$dir"
    {
        echo '#!/bin/bash'
        printf '%q ' "$@"; printf '> %q 2>&1\n' "$log"
        printf 'echo "exit=$?" >> %q\n' "$log"
    } > "$runner"
    cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$runner</string></array>
<key>RunAtLoad</key><true/>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
    launchctl bootout "$domain/$label" 2>/dev/null || true
    launchctl bootstrap "$domain" "$plist"
    echo "$label"
    ;;
stop)
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist" "$runner"
    ;;
*)
    sed -n '2,13p' "$0"; exit 1
    ;;
esac
