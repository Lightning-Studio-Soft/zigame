#!/usr/bin/env bash
# Whether GitHub refused to start the release workflow (docs/PACKAGING.md -> "What signs a release"):
#
#   GH_TOKEN=<token with actions: read> tools/ci/release_refused.sh <commit | nightly>
#
# A workflow that GitHub cannot read, or that names an action which the repository's settings do not allow,
# starts no job at all: a pull request has no trial, a night has none, and a version tag makes no release, for no
# platform. Nothing in that workflow can say so, and among a pull request's checks it does not appear. So ci.yml
# asks, in a check that a merge needs: for a pull request's commit how its newest run of release.yml ended,
# and at night how the newest night's did. A commit that changes nothing of the release has no such run,
# which is fine.
#
# When GitHub does not answer within a minute, a warning says so and nothing fails. $GH names another gh
# (tools/ci/release_refused_test.sh has a stand-in for it).
set -euo pipefail

[ $# = 1 ] && [[ "$1" =~ ^([0-9a-f]{40}|nightly)$ ]] || { echo "usage: tools/ci/release_refused.sh <commit | nightly>" >&2; exit 2; }
repo="${GITHUB_REPOSITORY:?}"
if [ "$1" = nightly ]; then runs="repos/$repo/actions/workflows/release.yml/runs?event=schedule&per_page=1"
else runs="repos/$repo/actions/runs?head_sha=$1&per_page=100"; fi

# An answer that does not come is no answer: the job this runs in has five minutes, and a merge needs it.
ask() { timeout "${ANSWER_WITHIN:-60}" "${GH:-gh}" api "$@"; }
unknown() { echo "::warning title=Nobody knows whether the release workflow starts::GitHub did not say how its run ended"; exit 0; }

# The newest comes first.
newest="$(ask "$runs" -q '[.workflow_runs[] | select(.path | startswith(".github/workflows/release.yml"))][0] // empty | [.conclusion // .status, .html_url, .id] | map(tostring) | join(" ")')" || unknown
run="${newest##* }" newest="${newest% *}"
# A workflow that GitHub cannot read ends as any that failed, but without a job.
if [ "${newest%% *}" = failure ]; then
    jobs="$(ask "repos/$repo/actions/runs/$run/jobs?per_page=1" -q .total_count)" || unknown
    if [ "$jobs" = 0 ]; then newest="startup_failure ${newest#* }"; fi
fi
case "$newest" in
    "") echo "release.yml has no run for this commit: it changes nothing of the release" ;;
    "startup_failure "*)
        echo "::error title=GitHub refused to start the release workflow::No job of it ran, so there is no trial, and a version tag would make no release for any platform. ${newest#* } says why: GitHub cannot read the file, or it names an action that is not allowed here. For an action, an admin of the repository allows it with the command in docs/PACKAGING.md (What signs a release). Then push again, or close the pull request and open it again."
        exit 1 ;;
    *) echo "GitHub started the release workflow (${newest%% *}): ${newest#* }" ;;
esac
