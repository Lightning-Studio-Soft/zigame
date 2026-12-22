#!/usr/bin/env bash
# What a CI run does with a change, by the kind of run it is (docs/TESTING.md -> "CI").
#
#   EVENT=<github.event_name> FULL=true ... bash tools/ci/modes.sh >> "$GITHUB_OUTPUT"
#
# It reads, each `true` or `false` but the first and REF:
#   EVENT                         pull_request, merge_group, push, schedule or workflow_dispatch
#   REF                           github.ref
#   FORK                          the pull request comes from another repository
#   FULL CORE SRC DOCS TOOLS WEB  what the change needs (tools/ci/changes.sh)
#   LIGHT                         no test of the engine reads it (tools/ci/changes.sh --light)
#   TESTED                        a push of a commit the merge queue tested (tools/ci/tested.sh)
#   FILL_LINUX _WINDOWS _MACOS    main has no caches for these packages there (tools/ci/caches.sh)
#   GPU_ONLY                      a run by hand of the GPU tier alone
#
# The kinds of run:
#   quick     a pull request, and a light change wherever it runs: the format, the docs, the tools'
#             tests, the browser's compile, zigame's compile; minutes, and no test tier
#   affected  a pull request from a fork: the tests its change can affect too, since its author has
#             no merge queue to show them a failure
#   queue     the whole core tier on Linux and Windows, both binaries and their play tests, and the
#             GPU tests nearest the change that fit in a few minutes
#   main      after a merge: what the queue left out (the whole GPU tier, the Mac, the benches, the
#             long fuzz), and builds, not runs, what fills a missing cache
#   whole     every night, by hand, and a push no queue tested: everything
set -euo pipefail

linux=none windows=none macos=none build_only=false
checks=false docs=false tools=false web=false binary=false play=false mac_check=false bench=false
windows_binary=false macos_binary=false gpu=false affected=none fuzz=none fuzz_iterations=1000
save_linux=false save_windows=false save_macos=false

case "$EVENT" in
pull_request) if [ "$FORK" = true ]; then kind=affected; else kind=quick; fi ;;
merge_group) kind=queue ;;
push) if [ "$TESTED" = true ]; then kind=main; else kind=whole; fi ;;
schedule | workflow_dispatch) kind=whole ;;
*) echo "tools/ci/modes.sh: no such event: '$EVENT'" >&2; exit 2 ;;
esac
if [ "$LIGHT" = true ]; then
    case "$kind" in
    queue | whole) kind=quick ;;
    main) kind=nothing ;;
    esac
fi
[ "$GPU_ONLY" = true ] && kind=gpu

# What the change's own files ask of the Linux checks.
own_checks() {
    docs="$DOCS" tools="$TOOLS" web="$WEB"
    if [ "$FULL" = true ] || [ "$SRC" = true ]; then binary=true; fi
    case "$FULL$SRC$DOCS$TOOLS$WEB" in *true*) checks=true ;; esac
}
# The change's own files, as `all`, `changed` or `none` of a tier.
reach() {
    if [ "$FULL" = true ]; then echo all; elif [ "$SRC" = true ]; then echo changed; else echo none; fi
}

case "$kind" in
nothing) ;;
quick) own_checks ;;
affected)
    own_checks
    play="$binary"
    linux="$(reach)" windows="$(reach)" macos="$(reach)" fuzz="$(reach)"
    # A doc the core tests read but cannot import.
    if [ "$CORE" = true ]; then linux=all; fi
    ;;
queue)
    linux=all windows=all
    checks=true docs=true tools=true web=true binary=true play=true mac_check=true windows_binary=true
    affected="$(reach)" fuzz="$(reach)"
    ;;
main)
    gpu=true macos=all macos_binary=true checks=true binary=true bench=true fuzz=all fuzz_iterations=5000
    build_only=true
    if [ "$FILL_LINUX" = true ]; then linux=all docs=true tools=true web=true mac_check=true; fi
    if [ "$FILL_WINDOWS" = true ]; then windows=all windows_binary=true; fi
    ;;
whole)
    linux=all windows=all macos=all
    checks=true docs=true tools=true web=true binary=true play=true mac_check=true bench=true
    windows_binary=true macos_binary=true gpu=true fuzz=all fuzz_iterations=5000
    ;;
gpu) gpu=true ;;
esac

# A cache is saved once for each set of packages, by a run on main, and again every night. More
# often, the runs on main would push one another's out of the repository's 10 GB.
if [ "$REF" = refs/heads/main ]; then
    case "$EVENT:$kind" in
    schedule:*) save_linux=true save_windows=true save_macos=true ;;
    push:main | push:whole | workflow_dispatch:whole)
        save_linux="$FILL_LINUX" save_windows="$FILL_WINDOWS" save_macos="$FILL_MACOS"
        ;;
    esac
fi

echo "a $EVENT of this change is a '$kind' run" >&2
for name in linux windows macos build_only checks docs tools web binary play mac_check bench \
    windows_binary macos_binary gpu affected fuzz fuzz_iterations save_linux save_windows save_macos; do
    echo "$name=${!name}"
done
