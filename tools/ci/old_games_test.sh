#!/usr/bin/env bash
# Tests for tools/ci/old_games.sh, the check that plays games of 1.0.0 with that version and with
# the build under test: each thing it looks at must fail it when it is wrong, or it guards nothing.
# A stand-in zigame answers here, so it downloads nothing and plays nothing:
#
#   bash tools/ci/old_games_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
command -v jq >/dev/null || { echo "tools/ci/old_games_test.sh: skipped, no jq on PATH"; exit 0; }
command -v pgrep >/dev/null || { echo "tools/ci/old_games_test.sh: skipped, no pgrep on PATH"; exit 0; }

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# The stand-in: the older zigame is a script in a store's folder, found by its path as the real one
# is. FAKE turns one answer wrong.
store="$scratch/zigame/engines/1.0.0-0000000000000000"
mkdir -p "$store"
cat > "$store/zigame" <<'OLDER'
#!/usr/bin/env bash
# Plays until the zigame that started it is gone, or a little longer when nothing ties them.
for _ in $(seq 60); do
    [ "$FAKE" = orphan ] || kill -0 "$1" 2>/dev/null || exit 0
    sleep 0.1
done
OLDER
cat > "$scratch/zigame.sh" <<'NEWER'
#!/usr/bin/env bash
dir="${2:-}"
answer() { # <state> <one-sided> <differences> <pictures> <tests> <replays>
    printf '{"state":"%s","note":"the disk is full","report":{"from":"1.0.0","to":"1.2.0","one_sided":%s,"one_sided_reason":"zigame 1.0.0 is not on this computer","differences":[%s],"compared":{"pictures":%s,"screens":3,"tests":%s,"replays":%s,"missed":0}}}\n' "$@"
}
row() { printf '{"severity":"%s","kind":"test","name":"jumps","what":"%s"}' "$1" "$2"; }
tried() {
    case "$FAKE" in
        refused) answer failed false "" 2 4 1 ;;
        one_sided) answer reported true "" 2 4 1 ;;
        broken | diverged | looks) answer reported false "$(row note "fine"),$(row "$FAKE" "it is not what it was")" 2 4 1 ;;
        slower) answer reported false "$(row slower "a stall")" 2 4 1 ;;
        no_tests) answer reported false "" 2 0 1 ;;
        no_replays) answer reported false "" 2 4 0 ;;
        one_undrawn) if [[ "$dir" == */sandbox3d ]]; then answer reported false "" 0 0 1; else answer reported false "" 0 4 1; fi ;;
        all_undrawn) answer reported false "" 0 0 1 ;;
        *) answer reported false "" 2 4 1 ;;
    esac
}
case "$1" in
    engine) [ "$FAKE" != offline ] ;;
    trust) ;;
    run)
        [ "$FAKE" = not_handed ] && exec sleep 5
        bash "$STORE/zigame" "$$" &
        wait
        ;;
    test)
        [ -e "$dir/upgraded" ] || exit "$([ "$FAKE" = fails_there ] && echo 1 || echo 0)"
        exit "$([ "$FAKE" = fails_here ] && echo 1 || echo 0)"
        ;;
    upgrade)
        case "$3 ${4:-}" in
            "--try ")
                [ "$FAKE" = never ] && exit 1
                bash "$STORE/zigame" "$$" &
                wait
                ;;
            take*) [ "$FAKE" = not_taken ] && exit 1; touch "$dir/upgraded" ;;
            leave*) ;;
            *) tried ;;
        esac
        ;;
    *) exit 64 ;;
esac
NEWER
chmod +x "$scratch/zigame.sh"

# check <what is wrong> <exit code> <words it has to say>
check() {
    local out code
    out="$(FAKE="$1" STORE="$store" OLD_GAMES_START=2 OLD_GAMES_END=2 bash tools/ci/old_games.sh "$scratch/zigame.sh" platformer sandbox3d 2>&1)"
    code=$?
    if [ "$code" = "$2" ] && grep -qF -- "$3" <<< "$out"; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "FAIL $1: exit $code, want $2 and \"$3\""
        printf '%s\n' "$out" | tail -8
    fi
}

check nothing 0 "2 games of 1.0.0 play as they did"
check slower 0 "slower: test jumps: a stall"
check offline 1 ""
check not_handed 1 "platformer, played: the older zigame was not started"
check fails_there 1 "platformer: its tests fail on its own version"
check never 1 "platformer, being upgraded: the older zigame was not started"
check orphan 1 "platformer, being upgraded: the older zigame plays on after this one was killed"
check refused 1 "sandbox3d: the upgrade was not tried"
check one_sided 1 "sandbox3d: only one side played: zigame 1.0.0 is not on this computer"
for severity in broken diverged looks; do
    check "$severity" 1 "sandbox3d: this zigame changes the game"
done
check no_tests 1 "platformer: no test was compared"
check no_replays 1 "platformer: no recording was compared"
check one_undrawn 0 "1.0.0 cannot draw here, so no test was compared of: sandbox3d"
check all_undrawn 1 "of more than half of the games no test was compared"
check not_taken 1 "platformer: the upgrade was not taken"
check fails_here 1 "platformer: its tests fail once it is upgraded"

echo "tools/ci/old_games_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
