#!/usr/bin/env bash
# Games made with zigame 1.0.0, opened with this build and with the 1.0.0 its release published
# (docs/PACKAGING.md -> "Engines kept side by side", "Upgrading a project"):
#
#   bash tools/ci/old_games.sh <zigame> [<game>...]
#
# The games are the museum's (tests/museum/1.0.0), all of them when none is named. The first one:
#
#   1. a command on it is handed to its own version, and its tests pass there;
#   2. a zigame that is killed while the older one plays takes that one with it, and `again` goes on;
#   3. its upgrade is taken, and its tests pass on this build.
#
# Each of them: `zigame upgrade --try` plays it on both, and nothing breaks, plays differently or
# looks different. Speed is printed and never judged: a shared runner stalls where it likes. 1.0.0
# ends where it has to draw and cannot (a Windows runner without a graphics card), and one play test
# that asks for a picture then takes the others of its game with it: such a game has its recording
# alone, and more than half of the games may not.
#
# Only a build made with -Drelease=true hands a project over, so this is a step of release.yml. It
# downloads the older zigame once, and needs git and jq.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
ZIGAME="${1:?usage: tools/ci/old_games.sh <zigame> [<game>...]}"
shift
museum=tests/museum/1.0.0
games=("$@")
if [ $# = 0 ]; then
    for folder in "$museum"/*/; do games+=("$(basename "$folder")"); done
fi
# How long the older zigame may take to start and to end, in seconds.
start_within="${OLD_GAMES_START:-180}"
end_within="${OLD_GAMES_END:-20}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0
# Games of which no play test could be compared, as 1.0.0 cannot draw here.
undrawn=()
fail() {
    echo "::error::$1"
    failed=1
}

# older_plays: whether a zigame of the store runs. Windows has no pgrep, and Git Bash's ps shows
# only the programs it started.
older_plays() {
    if command -v powershell.exe >/dev/null; then
        [ -n "$(powershell.exe -NoProfile -Command "(Get-Process zigame -ErrorAction SilentlyContinue | Where-Object Path -match 'zigame.engines.1\.0\.').Id")" ]
    else
        pgrep -f 'zigame/engines/1\.0\.' >/dev/null
    fi
}

# wait_until <seconds> <command...>: whether it came true in time.
wait_until() {
    local end=$((SECONDS + $1))
    shift
    until "$@"; do
        [ "$SECONDS" -lt "$end" ] || return 1
        sleep 0.2
    done
}
older_gone() { ! older_plays; }

# starts_and_ends <what it is> <command...>: the command has to start the older zigame, and that one
# has to be gone soon after the command is killed.
starts_and_ends() {
    local what="$1" id
    shift
    "$@" > "$work/killed.out" 2>&1 &
    id=$!
    if wait_until "$start_within" older_plays; then
        kill -9 "$id"
        wait_until "$end_within" older_gone || fail "$what: the older zigame plays on after this one was killed"
    else
        kill -9 "$id" 2>/dev/null
        fail "$what: the older zigame was not started"
        cat "$work/killed.out"
    fi
    wait "$id" 2>/dev/null
}

# judge <game> <answer>: what the try of a game found, and whether it may be so.
judge() {
    if ! jq -e '.state == "reported"' "$2" >/dev/null 2>&1; then
        fail "$1: the upgrade was not tried"
        cat "$2"
        return
    fi
    jq -r --arg game "$1" '.report
        | "\($game), \(.from) and \(.to): pictures \(.compared.pictures), screens \(.compared.screens), tests \(.compared.tests), recordings \(.compared.replays), not compared \(.compared.missed)",
          (.differences[] | "    \(.severity): \(.kind) \(.name): \(.what)")' "$2"
    jq -e '.report.one_sided | not' "$2" >/dev/null || fail "$1: only one side played: $(jq -r .report.one_sided_reason "$2")"
    jq -e '[.report.differences[] | select(.severity | IN("broken", "diverged", "looks"))] | length == 0' "$2" >/dev/null ||
        fail "$1: this zigame changes the game"
    jq -e '.report.compared.replays > 0' "$2" >/dev/null || fail "$1: no recording was compared"
    if jq -e '.report.compared.tests == 0' "$2" >/dev/null; then
        if jq -e '.report.compared.pictures > 0' "$2" >/dev/null; then fail "$1: no test was compared"; else undrawn+=("$1"); fi
    fi
}

"$ZIGAME" engine fetch 1.0.0 || exit 1

first="${games[0]}"
for game in "${games[@]}"; do
    cp -r "$museum/$game" "$work/$game" || exit 1
    # Where a project keeps its recordings, and an upgrade looks for them.
    mkdir -p "$work/$game/replays" && mv "$work/$game/play.replay" "$work/$game/replays/" || exit 1
    # A game with a package of its own is a stranger's until a person says otherwise.
    "$ZIGAME" trust add "$work/$game" > "$work/trust.out" 2>&1 || {
        cat "$work/trust.out"
        exit 1
    }
done

# An upgrade is one checkpoint more, so there has to be a first.
git -C "$work/$first" init -q &&
    git -C "$work/$first" add -A &&
    git -C "$work/$first" -c user.name=ci -c user.email=ci@localhost commit -qm "as 1.0.0 left it" || exit 1
starts_and_ends "$first, played" "$ZIGAME" run "$work/$first" --headless --seconds 3600
"$ZIGAME" test "$work/$first" || fail "$first: its tests fail on its own version"
starts_and_ends "$first, being upgraded" "$ZIGAME" upgrade "$work/$first" --try
"$ZIGAME" upgrade "$work/$first" again --json > "$work/$first.json"
judge "$first" "$work/$first.json"
"$ZIGAME" upgrade "$work/$first" take || fail "$first: the upgrade was not taken"
"$ZIGAME" test "$work/$first" || fail "$first: its tests fail once it is upgraded"

for game in "${games[@]}"; do
    [ "$game" != "$first" ] || continue
    "$ZIGAME" upgrade "$work/$game" --try --json > "$work/$game.json"
    judge "$game" "$work/$game.json"
    "$ZIGAME" upgrade "$work/$game" leave >/dev/null
done
[ "${#undrawn[@]}" = 0 ] || echo "1.0.0 cannot draw here, so no test was compared of: ${undrawn[*]}"
[ $((${#undrawn[@]} * 2)) -le "${#games[@]}" ] || fail "of more than half of the games no test was compared"
[ "$failed" = 0 ] && echo "${#games[@]} games of 1.0.0 play as they did"
exit "$failed"
