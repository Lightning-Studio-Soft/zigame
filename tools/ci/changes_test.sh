#!/usr/bin/env bash
# Tests for tools/ci/changes.sh, the table that decides which of CI's checks a change runs.
# CI runs it before it trusts the table; run it locally after you change a rule:
#
#   bash tools/ci/changes_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0

# expect <name> <the checks that must be on, or "none"> <path>...
expect() {
    local name="$1" want="$2" got line expected="" check
    shift 2
    got="$(printf '%s\n' "$@" | bash tools/ci/changes.sh 2>/dev/null)" || { echo "FAIL $name: changes.sh exited $?"; failed=$((failed + 1)); return; }
    [ "$want" = all ] && want="full near binary docs tools rest web"
    for check in full near binary docs tools rest web; do
        case " $want " in *" $check "*) line="$check=true" ;; *) line="$check=false" ;; esac
        expected="$expected$line"$'\n'
    done
    if [ "$got"$'\n' = "$expected" ]; then
        passed=$((passed + 1))
    else
        echo "FAIL $name"
        echo "  paths: $*"
        echo "  want:  $(printf %s "$expected" | tr "\n" " ")"
        echo "  got:   $(printf %s "$got" | tr "\n" " ")"
        failed=$((failed + 1))
    fi
}

# Docs: the docs/*.md files are compiled into the engine and a few of its tests read them, so they
# run those too; the other Markdown runs only the docs checks.
expect "a doc the engine embeds runs the docs checks and the tests that read it" "docs tools near" docs/EDITOR.md
expect "a picture in docs/ runs the docs checks" "docs tools" docs/media/icon.png
expect "the README runs the docs checks only" "docs tools" README.md
expect "AGENTS.md runs the docs checks (its size cap is a docs-site test)" "docs tools" AGENTS.md
expect "CHANGELOG.md runs the docs checks (the changelog's check)" "docs tools" CHANGELOG.md
expect "the notices the engine embeds run the tests that read them" "near" THIRD_PARTY_NOTICES.md
expect "the licence the engine embeds runs the tests that read it" "near" LICENSE
expect "a .github Markdown file runs the docs checks" "docs tools" .github/SECURITY.md
expect "the folder guides in src/ run the tools tests (the graph reads them)" "tools" src/CLAUDE.md src/ops/CLAUDE.md
expect "a guide inside a template is part of the engine" "near binary docs web" src/templates/swarmfall/CLAUDE.md
expect "agent files and dev-shell files run nothing" none CLAUDE.md .claude/skills/graph/SKILL.md flake.nix flake.lock .gitignore Taskfile.yml
expect "issue templates, CODEOWNERS and dependabot run nothing" none .github/ISSUE_TEMPLATE/bug_report.yml .github/CODEOWNERS .github/dependabot.yml

# Code.
expect "engine code runs the tests near it, the binary, the docs site and the wasm check" "near binary docs web" src/ops/ops.zig
expect "an engine shader is engine code too" "near binary docs web" src/shaders/pbr.wgsl
expect "what the server program imports asks for the job that builds it" "near binary docs web" src/server_main.zig src/cli/test_commands.zig src/runtime/standalone.zig src/gpu/headless.zig
step="$(awk '/^      - / { step = "" } { step = step $0 "\n" } /zig build server / { print step; exit }' .github/workflows/ci.yml)"
case "$step" in
    *"if: needs.changes.outputs.binary == 'true'"*) passed=$((passed + 1)) ;;
    *) echo "FAIL no step of ci.yml builds zigame-server whenever the binary is built"; failed=$((failed + 1)) ;;
esac
expect "the runner runs everything" all game/main.zig
expect "a vendored port runs everything" all vendor/lua/PORTING.md
expect "a test fixture runs everything" all tests/ui/lint-baseline.json
expect "a bundled font runs everything" all assets/fonts/bundled.zig
expect "the build script runs everything" all build.zig
expect "a new dependency runs everything" all build.zig.zon
expect "the Zig pin runs everything" all .zigversion
expect "line-ending rules run everything" all .gitattributes
expect "the Zig wrapper runs everything" all tools/zig
expect "the Zig installer runs everything" all tools/zig_bump.sh
expect "the Zig checksums run everything" all tools/zig_sums.txt
expect "a tools file named like the wrapper is just a tool" "tools" tools/zigzag.sh
expect "the workflows run everything" all .github/workflows/ci.yml
expect "the release workflow and its tests run the tools tests: no other job reads them" "tools" .github/workflows/release.yml tools/ci/release_flags.sh tools/ci/release_runtime_test.sh tools/ci/channel_pre_test.sh tools/ci/engine_list_test.sh tools/ci/old_games.sh tools/ci/old_games_test.sh
expect "so do its check of the Windows files and the Mac's signing" "tools" tools/ci/defender.ps1 tools/mac/ci_keychain.sh tools/mac/sign_release_test.sh tools/ci/release_windows.sh tools/windows/signed.txt
expect "this table runs everything" all tools/ci/changes.sh

# Tools and the browser build.
expect "a release tool runs the tools tests" "tools" tools/docs_site/site.zig tools/changelog/main.zig
expect "the graph runs the tools tests" "tools" tools/code_graph/main.zig
expect "what reads the server program after its build runs that build" "tools binary" tools/server/link_check.zig
expect "the server's container scripts run the tools tests" "tools" tools/server/build.sh tools/server/Dockerfile
expect "the perf checker's tests are in the rest of the core step, with the tools'" "rest" tools/perf_check/perf_check.zig
expect "a browser-build tool runs the wasm check" "web" tools/web/check.mjs
expect "the web page is compiled into the engine" "web near" web/page.zig web/zigame.js

# Several paths add up; anything unknown runs everything.
expect "a doc and a web tool add up" "docs tools near web" docs/EDITOR.md tools/web/check.mjs
expect "a doc and a code change add up" "near binary docs tools web" docs/EDITOR.md src/ops/ops.zig
expect "code and the build script run everything" all src/ops/ops.zig build.zig
expect "an unknown folder runs everything" all examples/new.zig
expect "a name only like a known one runs everything" all README.md.orig
expect "no paths at all run everything" all ""
got="$(printf 'docs/EDITOR.md\r\n' | bash tools/ci/changes.sh 2>/dev/null | tr '\n' ' ')"
if [ "$got" = "full=false near=true binary=false docs=true tools=true rest=false web=false " ]; then passed=$((passed + 1)); else echo "FAIL a CRLF path is read as its path: $got"; failed=$((failed + 1)); fi

# Every file in the tree is named by a rule, so the fallback is never what decides.
# A change is light only when every path is one no engine test and no other job reads.
light() { # <name> <true|false> <path>...
    local name="$1" want="$2" got
    shift 2
    got="$(printf '%s\n' "$@" | bash tools/ci/changes.sh --light 2>/dev/null)"
    if [ "$got" = "$want" ]; then passed=$((passed + 1)); else echo "FAIL $name: got '$got'"; failed=$((failed + 1)); fi
}
light "a release-only change is light" true .github/workflows/release.yml tools/ci/release_runtime_test.sh tools/release/channel_pre.sh tools/ci/engine_list_test.sh tools/ci/old_games.sh tools/release/engine_list.sh CHANGELOG.md
light "so is one to how a release is signed and checked" true tools/mac/sign_release.sh tools/ci/defender.ps1 tools/ci/release_windows.sh tools/windows/check_signed.ps1 tools/windows/signed.txt
light "the test of CI's own Defender step is not" false tools/ci/defender_test.sh
light "the README alone is light" true README.md
light "one engine file beside them is not" false .github/workflows/release.yml src/version.zig
light "the CI workflow is not" false .github/workflows/ci.yml
light "the test runner is not" false tools/test_runner/slow-tests-lavapipe.tsv
light "a doc the engine embeds is not" false docs/EDITOR.md
light "the build script is not" false build.zig
light "no paths read is not" false ""

unlisted="$(git ls-tree -r --name-only HEAD | bash tools/ci/changes.sh --unlisted)"
if [ -z "$unlisted" ]; then
    passed=$((passed + 1))
else
    echo "FAIL these tracked paths are named by no rule in tools/ci/changes.sh; add one:"
    echo "$unlisted" | head -20 | sed 's/^/  /'
    failed=$((failed + 1))
fi

echo "tools/ci/changes_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
