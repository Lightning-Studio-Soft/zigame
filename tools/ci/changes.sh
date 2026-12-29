#!/usr/bin/env bash
# Which of CI's checks a change needs, from the paths it changes (docs/TESTING.md -> "CI").
#
#   git diff --no-renames --name-only <base> <head> | tools/ci/changes.sh
#   tools/ci/changes.sh --unlisted < paths   # print the paths no rule names (tools/ci/changes_test.sh)
#   tools/ci/changes.sh --light < paths      # `true` when no test of the engine reads any path
#
# Prints one `<check>=true|false` line per check, for $GITHUB_OUTPUT. A pull request and a push to
# main run the ones that are true, on Linux; the nightly run and one by hand run everything
# (tools/ci/modes.sh).
#   full    the change can reach any test: every other check too
#   near    the test files nearest the change that fit in a few minutes (tools/ci/plan.sh)
#   binary  zigame's compile and its play tests, the server program's compile, and the compile checks
#           for macOS and Windows
#   docs    the changelog's check and the docs site
#   tools   `zig build test:tools`
#   rest    `zig build test:rest`: the tools' tests, perf-check's and the server's
#   web     `zig build web-check`, and `node tools/web/check.mjs --no-browser`
# On stderr it says, per path, what it needs.
#
# The table below decides; the first rule a path matches wins. A path that no rule names needs
# everything, and tools/ci/changes_test.sh fails until a rule names it. No input needs everything too.
set -euo pipefail

# <ERE over the whole repo-relative path>  <checks, or - for none>
rules='
^\.github/workflows/release\.yml$                      tools
^tools/ci/((release_[a-z_]+|channel_pre_test|engine_list_test|old_games(_test)?)\.sh|defender\.ps1)$      tools
^\.github/(workflows|actions)/                        full
^\.github/[^/]+\.md$                                  docs tools
^\.github/                                            -
^tools/ci/                                            full
^tools/zig(\.cmd|_bump\.sh|_sums\.txt)?$              full
^tools/web/                                           web
^tools/perf_check/                                    rest
^tools/server/[^/]+\.zig$                            tools binary
^tools/                                               tools
^src/([^/]+/)?CLAUDE\.md$                             tools
^src/                                                 near binary docs web
^(game|vendor|tests|assets)/                          full
^(build\.zig|build\.zig\.zon|\.zigversion|\.gitattributes)$   full
^docs/[^/]+\.md$                                      docs tools near
^docs/                                                docs tools
^(README|AGENTS|CHANGELOG|CONTRIBUTING)\.md$          docs tools
^(THIRD_PARTY_NOTICES\.md|LICENSE)$                   near
^web/                                                 web near
^CLAUDE\.md$                                          -
^\.claude/                                            -
^\.gitignore$                                         -
^flake\.(nix|lock)$                                   -
^Taskfile\.yml$                                       -
'

# Files no test of the engine reads and no job but the release's runs: a commit that changes
# nothing else is as well tested as the one before it (tools/ci/release_gate.sh).
light='^(\.github/workflows/release\.yml|tools/ci/((release_[a-z_]+|channel_pre_test|engine_list_test|old_games(_test)?)\.sh|defender\.ps1)|tools/(release|mac|windows)/.+|(README|AGENTS|CHANGELOG|CONTRIBUTING|CLAUDE)\.md|\.github/[^/]+\.md|\.claude/.+)$'

checks="full near binary docs tools rest web"

if [ "${1:-}" = --light ]; then
    paths=0
    while IFS= read -r path || [ -n "$path" ]; do
        path="${path%$'\r'}"
        [ -n "$path" ] || continue
        paths=$((paths + 1))
        [[ "$path" =~ $light ]] || { echo "$path: a test of the engine may read it" >&2; echo false; exit 0; }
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
