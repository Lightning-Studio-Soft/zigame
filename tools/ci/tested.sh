#!/usr/bin/env bash
# Whether this CI run is a push to main of a commit the merge queue already tested
# (docs/TESTING.md -> "CI"). It prints one line for $GITHUB_OUTPUT, `tested=true` or
# `tested=false`, and why on stderr; it always exits 0.
#
# When the merge queue merges a pull request, main becomes the very commit its merge_group run
# tested, and the push run that follows exists only to save the caches. So a push whose commit
# has a merge_group run of this same workflow whose required checks passed is `tested`: its jobs
# build what they build, so the caches they save are the same, and run no test. The required
# checks decide, as they do for the queue: an optional one (a Mac that got no runner) may fail, or
# still be going when the queue merges. Anything else runs every test: another event, a push with
# no such run (an admin's bypass, a run by hand), a run whose required checks did not all pass, a
# failed call or an answer it cannot read. Never a guess.
#
#   GH_TOKEN=<token with actions: read> bash tools/ci/tested.sh
#
# It reads the runner's GITHUB_EVENT_NAME, GITHUB_SHA, GITHUB_REPOSITORY and
# GITHUB_WORKFLOW_REF, and calls ZIGAME_CI_GH (default `gh`; tools/ci/tested_test.sh's fake).
set -uo pipefail

no() {
    echo "every test runs: $*" >&2
    echo "tested=false"
    exit 0
}

event="${GITHUB_EVENT_NAME:-}"
sha="${GITHUB_SHA:-}"
repo="${GITHUB_REPOSITORY:-}"
gh="${ZIGAME_CI_GH:-gh}"
# owner/repo/.github/workflows/ci.yml@refs/heads/main -> .github/workflows/ci.yml
workflow="${GITHUB_WORKFLOW_REF:-}"
workflow="${workflow%%@*}"
workflow="${workflow#"$repo"/}"

[ "$event" = push ] || no "a ${event:-run with no event} is not a push"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || no "'$sha' is not a commit's SHA"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || no "'$repo' is not a repository"
[[ "$workflow" =~ ^\.github/workflows/[A-Za-z0-9_.-]+$ ]] || no "'$workflow' is not a workflow file"
command -v jq > /dev/null || no "no jq to read the answer with"
command -v "$gh" > /dev/null || no "no $gh to ask with"

# The checks main requires; each is a job of ci.yml that sums up its runner's jobs.
required='["ubuntu-latest", "windows-latest"]'

url="repos/$repo/actions/workflows/${workflow##*/}/runs?head_sha=$sha&event=merge_group&per_page=100"
# gh's own words about a failure go to the log, on stderr.
answer="$("$gh" api "$url")" || no "the call failed with exit code $?: ${answer:0:300}"
# The answer is checked whole, not trusted for the query's filters.
runs="$(jq -r --arg sha "$sha" --arg path "$workflow" '
    .workflow_runs[] | select(.head_sha == $sha and .event == "merge_group" and .path == $path)
    | "\(.id) \(.conclusion // .status) \(.html_url)"' <<< "$answer" 2>&1)" ||
    no "the answer is not a list of runs: ${runs:0:300}"

run=""
while read -r id conclusion link; do
    [ -n "$id" ] || continue
    if [ "$conclusion" != success ]; then
        [[ "$id" =~ ^[0-9]+$ ]] || no "'$id' is not a run's id"
        jobs="$("$gh" api "repos/$repo/actions/runs/$id/jobs?per_page=100")" || no "the call failed with exit code $?: ${jobs:0:300}"
        jq -e --argjson required "$required" '
            [.jobs[] | select(.conclusion == "success") | .name] as $passed | all($required[]; IN($passed[]))' <<< "$jobs" > /dev/null 2>&1 || continue
    fi
    run="$link"
    break
done <<< "$runs"
[ -n "$run" ] || no "no merge-queue run of $workflow whose required checks passed tested $sha"

echo "the merge queue tested $sha in $run: every job builds what it builds and runs no test" >&2
echo "tested=true"
