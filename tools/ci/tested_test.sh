#!/usr/bin/env bash
# Tests for tools/ci/tested.sh, which says whether a push to main is of a commit the merge queue
# already tested. A fake `gh` answers here. CI runs it before it trusts the script; run it
# locally after you change the script:
#
#   bash tools/ci/tested_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
command -v jq > /dev/null || { echo "tools/ci/tested_test.sh: needs jq"; exit 2; }

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# The fake gh: it writes its arguments down, prints $scratch/answer and exits $scratch/code.
cat > "$scratch/gh" << 'EOF'
#!/usr/bin/env bash
here="$(dirname "$0")"
printf '%s\n' "$*" >> "$here/args"
case "$*" in */jobs\?*) cat "$here/jobs" ;; *) cat "$here/answer" ;; esac
exit "$(cat "$here/code")"
EOF
chmod +x "$scratch/gh"

sha=dce7178cc12c9007aea923cb5a5401f93d4fbb69
other=f66714a4e8334fb6d7e0716036a16833db444060
repo=example/zigame
path=.github/workflows/ci.yml

# run_json <id> <event> <head sha> <status> <conclusion> [path]: one run as the API lists it.
run_json() {
    printf '{"id":%s,"event":"%s","head_sha":"%s","status":"%s","conclusion":%s,"path":"%s","html_url":"https://github.com/%s/actions/runs/%s"}' \
        "$1" "$2" "$3" "$4" "$5" "${6:-$path}" "$repo" "$1"
}
# answer <exit code> <runs, comma-separated>: what the fake gh says next.
answer() {
    echo "$1" > "$scratch/code"
    local runs="$2"
    printf '{"total_count":%s,"workflow_runs":[%s]}\n' "$(grep -o '"id":' <<< "$runs" | wc -l)" "$runs" > "$scratch/answer"
    : > "$scratch/args"
}
green="$(run_json 50080619795 merge_group "$sha" completed '"success"')"
# jobs <ubuntu's conclusion> <windows'> <macos'>: the jobs of a run, as the fake gh lists them.
jobs() {
    printf '{"jobs":[{"name":"ubuntu-latest","conclusion":%s},{"name":"windows-latest","conclusion":%s},{"name":"macos-latest","conclusion":%s}]}\n' "$1" "$2" "$3" > "$scratch/jobs"
}
jobs '"failure"' '"success"' '"success"'

# run <event> [sha]: tested.sh's stdout in $out, its exit code in $code.
run() {
    out="$(GITHUB_EVENT_NAME="$1" GITHUB_SHA="${2-$sha}" GITHUB_REPOSITORY="$repo" \
        GITHUB_WORKFLOW_REF="$repo/$path@refs/heads/main" ZIGAME_CI_GH="${GH:-$scratch/gh}" \
        bash tools/ci/tested.sh 2> "$scratch/stderr")"
    code=$?
}

check() { # <name> <condition result>
    if [ "$2" = 0 ]; then
        passed=$((passed + 1))
    else
        echo "FAIL $1"
        echo "  exit:   $code"
        echo "  out:    $out" | cut -c1-400
        echo "  stderr: $(head -5 "$scratch/stderr")"
        echo "  gh:     $(cat "$scratch/args" 2> /dev/null)"
        failed=$((failed + 1))
    fi
}
# Exactly one line on stdout, the one $GITHUB_OUTPUT takes, and exit 0 whatever the answer:
# a failed call never fails the job, it runs every test.
says() { [ "$code" = 0 ] && [ "$out" = "tested=$1" ]; }
asked_nothing() { [ ! -s "$scratch/args" ]; }

answer 0 "$green"
run push
check "a push of a commit with a green merge-queue run only builds" "$(says true; echo $?)"
check "it asks for this workflow's successful merge-queue runs of this commit" "$(grep -qxF "api repos/$repo/actions/workflows/ci.yml/runs?head_sha=$sha&event=merge_group&per_page=100" "$scratch/args"; echo $?)"
check "it names the run that tested the commit" "$(grep -qF "https://github.com/$repo/actions/runs/50080619795" "$scratch/stderr"; echo $?)"

answer 0 "$(run_json 1 merge_group "$sha" completed '"failure"'),$(run_json 2 push "$sha" completed '"success"'),$green"
run push
check "a green run among others for the commit is enough" "$(says true; echo $?)"

answer 0 "$(run_json 3 merge_group "$other" completed '"success"')"
run push
check "a green merge-queue run of another commit runs everything" "$(says false; echo $?)"

answer 0 "$(run_json 4 merge_group "$sha" completed '"failure"')"
run push
check "a merge-queue run whose required check failed runs everything" "$(says false; echo $?)"

jobs '"success"' '"success"' '"failure"'
run push
check "a merge-queue run that only the optional Mac failed is tested" "$(says true; echo $?)"
check "it asks for that run's jobs" "$(grep -qxF "api repos/$repo/actions/runs/4/jobs?per_page=100" "$scratch/args"; echo $?)"

answer 0 "$(run_json 4 merge_group "$sha" in_progress null)"
jobs '"success"' '"success"' null
run push
check "a merge-queue run whose Mac is still going when the queue merges is tested" "$(says true; echo $?)"

jobs '"success"' null null
run push
check "a merge-queue run whose required check is still going runs everything" "$(says false; echo $?)"

echo '<html>502</html>' > "$scratch/jobs"
run push
check "a list of jobs that is not JSON runs everything" "$(says false; echo $?)"
jobs '"failure"' '"success"' '"success"'

answer 0 "$(run_json 5 merge_group "$sha" completed '"cancelled"')"
run push
check "a cancelled merge-queue run runs everything" "$(says false; echo $?)"

answer 0 "$(run_json 6 merge_group "$sha" in_progress null)"
run push
check "a merge-queue run still going runs everything" "$(says false; echo $?)"

answer 0 "$(run_json 7 push "$sha" completed '"success"'),$(run_json 8 pull_request "$sha" completed '"success"')"
run push
check "a green run of another event runs everything" "$(says false; echo $?)"

answer 0 "$(run_json 9 merge_group "$sha" completed '"success"' .github/workflows/release.yml)"
run push
check "a green merge-queue run of another workflow runs everything" "$(says false; echo $?)"

answer 0 ""
run push
check "no merge-queue run (an admin's bypass, a run by hand) runs everything" "$(says false; echo $?)"

answer 1 ""
echo '{"message":"Resource not accessible by integration","status":"403"}' > "$scratch/answer"
run push
check "an API error runs everything" "$(says false; echo $?)"

answer 0 ""
printf '{"total_count":1,"workflow_runs":[{"id":10,"head_sha":"%s"' "$sha" > "$scratch/answer"
run push
check "an answer cut short runs everything" "$(says false; echo $?)"

answer 0 ""
echo '<html><body>502 Bad Gateway</body></html>' > "$scratch/answer"
run push
check "an answer that is not JSON runs everything" "$(says false; echo $?)"

answer 0 "$green"
GH="$scratch/no-such-gh" run push
check "no gh runs everything" "$(says false; echo $?)"

for event in pull_request merge_group schedule workflow_dispatch; do
    answer 0 "$green"
    run "$event"
    check "a $event runs everything and asks nothing" "$(says false && asked_nothing; echo $?)"
done

answer 0 "$green"
run push ""
check "a push with no commit runs everything and asks nothing" "$(says false && asked_nothing; echo $?)"

answer 0 "$green"
run push "$sha; rm -rf /"
check "a commit that is not a SHA runs everything and asks nothing" "$(says false && asked_nothing; echo $?)"

echo "tools/ci/tested_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
