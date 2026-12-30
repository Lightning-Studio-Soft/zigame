#!/usr/bin/env bash
# Tests for ci.yml's closing jobs, the checks `main` requires (`ubuntu-latest`, `windows-latest`,
# `macos-latest`): each is red when a job it waits for failed or was cancelled, or `changes` did not
# pass, and green when all passed or had nothing to do. Their step runs here as GitHub runs it, in the
# environment the workflow gives it, with a night's outputs: `changes` hands on every system's lists of
# tests, which are longer together than Linux lets one variable be.
#
#   bash tools/ci/closing_jobs_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
workflow="${WORKFLOW:-.github/workflows/ci.yml}"
command -v jq > /dev/null || { echo "tools/ci/closing_jobs_test.sh: skipped, no jq on PATH"; exit 0; }

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
passed=0
failed=0
check() { # <name> <0 when it holds>
    if [ "$2" = 0 ]; then passed=$((passed + 1)); else
        echo "FAIL $1"
        sed 's/^/  | /' "$scratch/out" 2> /dev/null | cut -c1-300 | tail -5
        failed=$((failed + 1))
    fi
}

# The first step of a job: its `env` as NAME=<expression> lines in <job>.env, its script in <job>.sh.
take() { # <job>
    awk -v job="  $1:" -v env="$scratch/$1.env" -v script="$scratch/$1.sh" '
        $0 == job { here = 1; next }
        here && (/^  [^ #]/ || (/^      - / && ++steps > 1)) { exit }
        here && /^        env:$/ { part = "env"; next }
        here && /^        run: \|$/ { part = "run"; next }
        here && part == "env" && /^          / { sub(/^ +/, ""); sub(/: /, "="); print > env; next }
        here && part == "run" && /^          / { print substr($0, 11) > script; next }
        /[^ ]/ { part = "" }
    ' "$workflow"
}

# What GitHub makes of an expression over $needs, for the few these jobs use.
value() { # <${{ expression }}>
    case "$1" in
        '${{ toJSON(needs) }}') printf '%s' "$needs" ;;
        "\${{ join(needs.*.result, ' ') }}") jq -r '[.[].result] | join(" ")' <<< "$needs" ;;
        '${{ needs.changes.result }}') jq -r '.changes.result' <<< "$needs" ;;
        *) echo "tools/ci/closing_jobs_test.sh knows no \"$1\"" >&2; return 1 ;;
    esac
}

# A night's `needs`: `changes` with a list of tests a system, and the other jobs, each "<job>=<result>".
long="$(head -c 60000 /dev/zero | tr '\0' x)"
make() { # <job=result...>
    needs="$(printf '%s\n' "$@" | jq -Rn --arg long "$long" '[inputs | split("=") | {key: .[0], value: {result: .[1], outputs: {}}}] | from_entries
        | .changes.outputs = {linux_matrix: $long, windows_matrix: $long, macos_matrix: $long}')"
}

ends() { # <job> <green|red> <name>
    local line variables=() code=0
    while IFS= read -r line; do
        line="${line%%=*}=$(value "${line#*=}")" || code=1
        variables+=("$line")
    done < "$scratch/$1.env"
    if [ "$code" = 0 ]; then env "${variables[@]}" bash -e "$scratch/$1.sh" > "$scratch/out" 2>&1; code=$?; fi
    # What a program ends with that found something wrong; one that never started ends with 126 or 127.
    if [ "$2" = green ]; then [ "$code" = 0 ]; else [ "$code" = 1 ]; fi
    check "$1 is $2 when $3 (it ended with $code)" $?
}

for job in ubuntu-latest windows-latest macos-latest; do
    take "$job"
    check "$job has a step with an environment and a script" "$([ -s "$scratch/$job.env" ] && [ -s "$scratch/$job.sh" ]; echo $?)"
    make changes=success one=success two=success
    ends "$job" green "every job passed"
    make changes=success one=success two=skipped
    ends "$job" green "a job had nothing to do"
    for result in failure cancelled; do
        make changes=success one=success two="$result"
        ends "$job" red "a job ended as $result"
        make changes="$result" one=skipped two=skipped
        ends "$job" red "changes ended as $result, and so nothing else ran"
    done
    make changes=skipped one=skipped two=skipped
    ends "$job" red "changes never ran"
done

# GitHub often has no Mac free, so every job on one waits for the repository's variable MAC_CHECKS.
: > "$scratch/out"
macs="$(awk '
    /^  [a-z_-]+:$/ { name = $1; asks = 0 }
    /^    if: / { asks = /&& vars\.MAC_CHECKS == .on./ }
    /^    runs-on: macos/ { print name (asks ? " asks" : " does not ask") }
' "$workflow")"
check "ci.yml has jobs on a Mac" "$([ -n "$macs" ]; echo $?)"
check "each job on a Mac asks MAC_CHECKS first ($(paste -sd' ' - <<< "$macs"))" "$(! grep -q "does not ask" <<< "$macs"; echo $?)"

echo "tools/ci/closing_jobs_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
