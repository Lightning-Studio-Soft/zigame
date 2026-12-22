#!/usr/bin/env bash
# What a CI run does with a change, by the kind of run it is (docs/TESTING.md -> "CI").
#
#   EVENT=<github.event_name> FULL=true ... bash tools/ci/modes.sh >> "$GITHUB_OUTPUT"
#
# It reads, each `true` or `false` but the first two:
#   EVENT                                    pull_request, push, schedule or workflow_dispatch
#   REF                                      github.ref
#   FULL NEAR BINARY DOCS TOOLS REST WEB     what the change needs (tools/ci/changes.sh)
#   FILL_LINUX                               main has no Linux cache for these packages (tools/ci/caches.sh)
#   GPU_ONLY                                 a run by hand of the GPU tier alone
#
# The kinds of run:
#   near    a pull request, and a push to main: what the change's own files ask for and the tests
#           nearest them, on Linux, in a few minutes
#   whole   every night, and by hand: everything, on Linux, Windows and a Mac
#   gpu     by hand with `gpu_only`: the whole GPU tier and nothing else
#
# It prints, for $GITHUB_OUTPUT:
#   near=changed|all|none                    the tests near the change (tools/ci/plan.sh)
#   checks, and binary docs tools rest web   the `linux checks` job, and what it runs
#   everything                               the core tier, Windows' and the Mac's checks, the benches
#                                            and the fuzzers
#   gpu                                      the whole GPU tier
#   save_linux save_windows save_macos       which runners' caches this run saves
set -euo pipefail

case "$EVENT" in
pull_request | push) kind=near ;;
schedule) kind=whole ;;
workflow_dispatch) if [ "$GPU_ONLY" = true ]; then kind=gpu; else kind=whole; fi ;;
*) echo "tools/ci/modes.sh: no such event: '$EVENT'" >&2; exit 2 ;;
esac

near=none checks=false binary=false docs=false tools=false rest=false web=false
everything=false gpu=false save_linux=false save_windows=false save_macos=false

# A cache is saved by a run on main alone, as every branch reads main's: the one pull requests use
# when main has none for these packages, and every runner's at night. Saved more often, they would
# push one another out of the repository's 10 GB.
if [ "$REF" = refs/heads/main ]; then
    case "$EVENT:$kind" in
    schedule:*) save_linux=true save_windows=true save_macos=true ;;
    *:near | *:whole) [ "$EVENT" = pull_request ] || save_linux="$FILL_LINUX" ;;
    esac
fi

case "$kind" in
near)
    if [ "$FULL" = true ]; then near=all; elif [ "$NEAR" = true ]; then near=changed; fi
    binary="$BINARY" docs="$DOCS" tools="$TOOLS" rest="$REST" web="$WEB"
    # What the cache holds is what the run that saves it built.
    if [ "$save_linux" = true ]; then binary=true docs=true tools=true rest=true web=true; fi
    case "$binary$docs$tools$rest$web" in *true*) checks=true ;; esac
    ;;
whole)
    everything=true gpu=true
    checks=true binary=true docs=true rest=true web=true
    ;;
gpu) gpu=true ;;
esac

echo "a $EVENT of this change is a '$kind' run" >&2
for name in near checks binary docs tools rest web everything gpu save_linux save_windows save_macos; do
    echo "$name=${!name}"
done
