#!/usr/bin/env bash
# Whether a release may be built from a commit: only when the whole GPU tier passed on it
# (docs/PACKAGING.md -> "The engine's release").
#
#   GH_TOKEN=<token with actions: read> bash tools/ci/release_gate.sh <commit>
#
# A pull request runs the tests nearest its change, and main the same after the merge
# (docs/TESTING.md -> "CI"), so a commit is on main before its whole GPU tier has run: that is the
# nightly run's, or one by hand. This finds a run of ci.yml on the commit whose GPU jobs (`gpu ubuntu
# 1/6` to `6/6`, `gpu ubuntu shaders`, `gpu windows ...`) are all there and passed. It waits for one
# that is still going, up to ZIGAME_CI_GATE_MINUTES (default 150). A commit with none, whose files no
# test of the engine reads (changes.sh --light), is answered for by the commit before it. Anything
# else is refused, with the command that runs them.
#
# It reads GITHUB_REPOSITORY and git's history; ZIGAME_CI_GH runs another gh, and
# ZIGAME_CI_GATE_PAUSE is the seconds between two looks (tools/ci/release_gate_test.sh).
set -euo pipefail

commit="$(git rev-parse --verify "${1:?usage: tools/ci/release_gate.sh <commit>}^{commit}")"
repo="${GITHUB_REPOSITORY:?}"
gh="${ZIGAME_CI_GH:-gh}"
pause="${ZIGAME_CI_GATE_PAUSE:-60}"
minutes="${ZIGAME_CI_GATE_MINUTES:-150}"

refuse() {
    echo "::error::no release from $commit: $*"
    echo "Run the whole GPU tier on it, and then this again:"
    echo "  gh workflow run ci.yml --repo $repo --ref <the tag> -f gpu_only=true"
    exit 1
}

# state <sha>: what its runs say of the GPU tier: `passed <run>`, `going`, `failed <run>` or `none`.
state() {
    local runs id event status link jobs said going=0 failed=""
    runs="$("$gh" api "repos/$repo/actions/workflows/ci.yml/runs?head_sha=$1&per_page=100" -q '.workflow_runs[] | "\(.id) \(.event) \(.status) \(.html_url)"')" || return 1
    while read -r id event status link; do
        [ -n "$id" ] || continue
        jobs="$("$gh" api --paginate "repos/$repo/actions/runs/$id/jobs?per_page=100" -q '.jobs[] | "\(.name)\t\(.conclusion // "going")"')" || return 1
        # An ordinary run on main skips the shaders' job by its full name, so that alone says nothing.
        said="$(awk -F'\t' -v status="$status" '
            $1 == "gpu ubuntu shaders" { shaders = $2; if ($2 == "skipped") next }
            $1 ~ /^gpu ubuntu [0-9]+\/[0-9]+$/ { split($1, words, " "); split(words[3], part, "/"); of = part[2]; seen[part[1]] = 1 }
            $1 ~ /^gpu windows / { windows = 1 }
            $1 ~ /^gpu (ubuntu|windows) [a-z0-9\/]+$/ { jobs++; if ($2 == "going") going = 1; else if ($2 != "success") bad = 1 }
            END {
                if (jobs == 0) { print "none"; exit }
                if (bad) { print "failed"; exit }
                if (going) { print "going"; exit }
                for (i = 1; i <= of; i++) if (!(i in seen)) { print "failed"; exit }
                # GitHub lists a job only once what it waits for is over. Without the one that reads the
                # shaders, or a part on Windows, a run has not passed yet, and one that is over never does.
                if (of > 0 && (shaders != "success" || !windows)) { print (status == "completed") ? "failed" : "going"; exit }
                print (of > 0) ? "passed" : "none"
            }' <<< "$jobs")"
        # One that has only begun has not listed its GPU jobs yet.
        case "$said $event $status" in
        "none push completed" | "none schedule completed" | "none workflow_dispatch completed") ;;
        "none push "* | "none schedule "* | "none workflow_dispatch "*) said=going ;;
        esac
        case "$said" in
        passed) echo "passed $link"; return ;;
        going) going=1 ;;
        failed) failed="$link" ;;
        esac
    done <<< "$runs"
    if [ "$going" = 1 ]; then echo going; elif [ -n "$failed" ]; then echo "failed $failed"; else echo none; fi
}

until=$((SECONDS + minutes * 60))
at="$commit"
while true; do
    said="$(state "$at")" || refuse "GitHub did not list its CI runs"
    case "$said" in
    passed*)
        echo "the whole GPU tier passed on $at: ${said#passed }"
        exit 0
        ;;
    failed*) refuse "the GPU tier failed on $at: ${said#failed }" ;;
    going)
        [ "$SECONDS" -lt "$until" ] || refuse "the GPU tier on $at was still going after $minutes minutes"
        echo "the GPU tier is still running on $at"
        sleep "$pause"
        ;;
    none)
        before="$(git rev-parse --verify -q "$at^1")" || refuse "the GPU tier never ran on $at"
        light="$(git diff --no-renames --name-only "$before" "$at" | bash "$(dirname "$0")/changes.sh" --light 2> /dev/null)"
        [ "$light" = true ] || refuse "the GPU tier never ran on $at"
        echo "no test of the engine reads what $at changes: looking at the commit before it"
        at="$before"
        ;;
    *) refuse "an answer it cannot read: $said" ;;
    esac
done
