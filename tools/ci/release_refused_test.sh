#!/usr/bin/env bash
# Tests for tools/ci/release_refused.sh, over a stand-in for gh that answers from a file.
#
#   bash tools/ci/release_refused_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
command -v jq > /dev/null || { echo "tools/ci/release_refused_test.sh: skipped, no jq on PATH"; exit 0; }

scratch="$(mktemp -d)" || exit 2
trap 'rm -rf "${scratch:?}"' EXIT
export ANSWER="$scratch/answer" ASKED="$scratch/asked"
cat > "$scratch/gh" <<'SH'
#!/usr/bin/env bash
[ -z "${DOWN:-}" ] || { echo "HTTP 502" >&2; exit 1; }
[ -z "${HANGS:-}" ] || sleep 20
[ "$1 $3" = "api -q" ] || exit 9
case "$2" in
    */jobs\?*) echo "$2" >> "$ASKED"; [ -z "${NO_JOBS_ANSWER:-}" ] || exit 1; jq -n --argjson jobs "${JOBS:-3}" '{total_count: $jobs}' | jq -r "$4" ;;
    *) echo "$2" > "$ASKED"; exec jq -r "$4" "$ANSWER" ;;
esac
SH
chmod +x "$scratch/gh"
commit="1111111111111111111111111111111111111111"

passed=0
failed=0
expect() { # <name> <exit code> <words> <argument> <runs: "file ending", newest first...>
    local name="$1" want="$2" words="$3" asked="$4" said status=0 run
    shift 4
    for run in "$@"; do
        jq -n --arg path "${run% *}" --arg ending "${run##* }" \
            '{path: $path, html_url: ("https://github.com/o/r/actions/runs/" + $ending), id: 4711} + (if $ending == "queued" then {status: "queued", conclusion: null} else {status: "completed", conclusion: $ending} end)'
    done | jq -s '{workflow_runs: .}' > "$ANSWER"
    said="$(GH="$scratch/gh" GITHUB_REPOSITORY=o/r bash tools/ci/release_refused.sh "$asked" 2>&1)" || status=$?
    if [ "$status" = "$want" ] && grep -qF -- "$words" <<< "$said"; then passed=$((passed + 1)); else
        echo "FAIL $name (exit $status): $said"
        failed=$((failed + 1))
    fi
}
release=".github/workflows/release.yml" ci=".github/workflows/ci.yml"

expect "a commit whose release workflow was refused" 1 "::error title=GitHub refused to start the release workflow::" "$commit" "$ci queued" "$release startup_failure"
expect "it says where GitHub says why" 1 "https://github.com/o/r/actions/runs/startup_failure says why" "$commit" "$release startup_failure"
expect "and who does what" 1 "an admin of the repository allows it with the command in docs/PACKAGING.md" "$commit" "$release startup_failure"
expect "a run with the branch's name after the file" 1 "refused" "$commit" "$release@refs/heads/x startup_failure"
expect "refused at first, and started once the setting was changed" 0 "GitHub started the release workflow (queued)" "$commit" "$release queued" "$release startup_failure"
expect "started, and refused since" 1 "refused" "$commit" "$release startup_failure" "$release success"
expect "one that runs still" 0 "(queued)" "$commit" "$release queued"
expect "one that failed on its own says so itself" 0 "(failure)" "$commit" "$release failure"
[ "$(tail -1 "$ASKED")" = "repos/o/r/actions/runs/4711/jobs?per_page=1" ] && passed=$((passed + 1)) || { echo "FAIL whose jobs it asks for: $(tail -1 "$ASKED")"; failed=$((failed + 1)); }
JOBS=0 expect "one that GitHub could not read failed without a job" 1 "refused" "$commit" "$release failure"
JOBS=0 expect "and it says where that stands" 1 "https://github.com/o/r/actions/runs/failure says why: GitHub cannot read the file" "$commit" "$release failure"
NO_JOBS_ANSWER=1 expect "nobody says how many jobs it had" 0 "::warning title=Nobody knows" "$commit" "$release failure"
expect "a commit without one" 0 "changes nothing of the release" "$commit" "$ci startup_failure"
expect "a commit without any run" 0 "changes nothing of the release" "$commit"
expect "the night's" 1 "refused" nightly "$release startup_failure"
[ "$(cat "$ASKED")" = "repos/o/r/actions/workflows/release.yml/runs?event=schedule&per_page=1" ] && passed=$((passed + 1)) || { echo "FAIL the night asks for $(cat "$ASKED")"; failed=$((failed + 1)); }
DOWN=1 expect "GitHub does not answer" 0 "::warning title=Nobody knows whether the release workflow starts::" "$commit" "$release startup_failure"
began=$SECONDS
HANGS=1 ANSWER_WITHIN=1 expect "GitHub's answer does not come" 0 "::warning title=Nobody knows whether the release workflow starts::" "$commit" "$release startup_failure"
[ $((SECONDS - began)) -lt 15 ] && passed=$((passed + 1)) || { echo "FAIL it waited $((SECONDS - began)) s for an answer that did not come"; failed=$((failed + 1)); }
expect "a branch's name is no commit" 2 "usage" main

# Where it is asked: at the end of the check that a merge needs. On a pull request GITHUB_SHA is a merge that GitHub
# made up, which has no run of the release workflow, so the commit asked for is the branch's own.
job="$(awk '/^  [a-z_-]+:$/ { on = ($1 == "ubuntu-latest:") } on && !/^ *(#|$)/' "${CI_WORKFLOW:-.github/workflows/ci.yml}")"
holds() { # <name> <the lines from one that starts them on> <the first of them>
    local have
    have="$(awk -v first="$3" -v lines="$(wc -l <<< "$2")" '$0 == first { left = lines } left > 0 { print; left-- }' <<< "$job")"
    if [ "$have" = "$2" ]; then passed=$((passed + 1)); else echo "FAIL ci.yml: $1:"; diff <(echo "$2") <(echo "$have"); failed=$((failed + 1)); fi
}
holds "what the check may do" "    permissions:
      contents: read
      actions: read
    steps:" "    permissions:"
holds "how it asks" "      - name: GitHub did not refuse the release workflow
        if: \${{ !cancelled() }}
        env:
          GH_TOKEN: \${{ github.token }}
          RUN_OF: \${{ github.event_name == 'schedule' && 'nightly' || github.event.pull_request.head.sha || github.sha }}
        run: bash tools/ci/release_refused.sh \"\$RUN_OF\"" "      - name: GitHub did not refuse the release workflow"
if [ "$(tail -1 <<< "$job")" = "        run: bash tools/ci/release_refused.sh \"\$RUN_OF\"" ]; then passed=$((passed + 1)); else echo "FAIL ci.yml: it is not the last thing that the check does"; failed=$((failed + 1)); fi
if grep -q "continue-on-error" <<< "$job"; then echo "FAIL ci.yml: the check passes over a failure"; failed=$((failed + 1)); else passed=$((passed + 1)); fi

echo "tools/ci/release_refused_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
