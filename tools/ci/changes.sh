#!/usr/bin/env bash
# Which of CI's checks a change needs, from the paths it changes (docs/TESTING.md -> "CI").
#
#   git diff --no-renames --name-only <base> <head> | tools/ci/changes.sh
#   tools/ci/changes.sh --unlisted < paths   # print the paths no rule names (tools/ci/changes_test.sh)
#   tools/ci/changes.sh --light < paths      # `true` when no path needs the merge queue's whole run
#
# Prints one `<check>=true|false` line per check, for $GITHUB_OUTPUT:
#   full   all a pull request can run: the whole core tier on all three runners (Linux, Windows,
#          a Mac); on Linux the binary, the play tests, the determinism check and every fuzz
#          target. The merge queue, main and the nightly run add the macOS compile, the long fuzz,
#          the benches, Windows' binary and the Mac's.
#   src    the core tier's test files that import a changed file (tools/ci/plan.sh), on all three
#          runners; the binary, the play tests and the fuzz targets that import one, on Linux
#   core   the whole core tier on the Linux runner
#   docs   the changelog's check and the docs site, on the Linux runner
#   tools  `zig build test:tools` on the Linux runner
#   web    `zig build web-check` on the Linux runner
# `full` turns on every other check. On stderr it says, per path, what it needs.
#
# The table below decides; the first rule a path matches wins. A path that no rule names runs
# everything, and tools/ci/changes_test.sh fails until a rule names it. No input runs everything too.
set -euo pipefail

# <ERE over the whole repo-relative path>  <checks, or - for none>
rules='
^\.github/workflows/release\.yml$                      tools
^tools/ci/(release_[a-z_]+|channel_pre_test)\.sh$      tools
^\.github/(workflows|actions)/                        full
^\.github/[^/]+\.md$                                  docs tools
^\.github/                                            -
^tools/ci/                                            full
^tools/zig(\.cmd|_bump\.sh|_sums\.txt)?$              full
^tools/web/                                           web
^tools/perf_check/                                    core
^tools/                                               tools
^src/([^/]+/)?CLAUDE\.md$                             tools
^src/                                                 src docs web
^(game|vendor|tests|assets)/                          full
^(build\.zig|build\.zig\.zon|\.zigversion|\.gitattributes)$   full
^docs/[^/]+\.md$                                      docs tools core
^docs/                                                docs tools
^(README|AGENTS|CHANGELOG|CONTRIBUTING)\.md$          docs tools
^(THIRD_PARTY_NOTICES\.md|LICENSE)$                   core
^web/                                                 web core
^CLAUDE\.md$                                          -
^\.claude/                                            -
^\.gitignore$                                         -
^flake\.(nix|lock)$                                   -
^Taskfile\.yml$                                       -
'

# What a merge-queue run may treat as a pull request does, when it is all a change holds: files no
# test of the engine reads and no job but the release's runs. Anything else in the queue runs
# everything.
light='^(\.github/workflows/release\.yml|tools/ci/(release_[a-z_]+|channel_pre_test)\.sh|tools/release/.+|(README|AGENTS|CHANGELOG|CONTRIBUTING|CLAUDE)\.md|\.github/[^/]+\.md|\.claude/.+)$'

checks="full core src docs tools web"

if [ "${1:-}" = --light ]; then
    paths=0
    while IFS= read -r path || [ -n "$path" ]; do
        path="${path%$'\r'}"
        [ -n "$path" ] || continue
        paths=$((paths + 1))
        [[ "$path" =~ $light ]] || { echo "$path: the merge queue runs everything" >&2; echo false; exit 0; }
    done
    if [ "$paths" -gt 0 ]; then echo true; else echo false; fi
    exit 0
fi

unlisted_only=0
case "${1:-}" in
    --unlisted) unlisted_only=1 ;;
    "") ;;
    *) echo "usage: tools/ci/changes.sh [--unlisted | --light] < paths" >&2; exit 2 ;;
esac

# The checks the path in $1 needs, or "unlisted".
needs() {
    local re wants
    while read -r re wants; do
        [ -n "$re" ] || continue
        if [[ "$1" =~ $re ]]; then
            echo "$wants"
            return
        fi
    done <<< "$rules"
    echo unlisted
}

on=" "
paths=0
while IFS= read -r path || [ -n "$path" ]; do
    path="${path%$'\r'}"
    [ -n "$path" ] || continue
    paths=$((paths + 1))
    wants="$(needs "$path")"
    if [ "$unlisted_only" = 1 ]; then
        [ "$wants" = unlisted ] && echo "$path"
        continue
    fi
    if [ "$wants" = unlisted ]; then
        echo "$path: no rule in tools/ci/changes.sh names it, so everything runs" >&2
        wants=full
    elif [ "$paths" -le 40 ]; then
        echo "$path: ${wants/-/nothing}" >&2
    fi
    for check in $wants; do
        case "$on" in *" $check "*) ;; *) on="$on$check " ;; esac
    done
done
[ "$unlisted_only" = 1 ] && exit 0

[ "$paths" -gt 40 ] && echo "... and $((paths - 40)) more paths" >&2
if [ "$paths" = 0 ]; then
    echo "no changed paths read, so everything runs" >&2
    on=" full "
fi
case "$on" in *" full "*) on=" $checks " ;; esac

for check in $checks; do
    case "$on" in *" $check "*) echo "$check=true" ;; *) echo "$check=false" ;; esac
done
