#!/usr/bin/env bash
# Which tests a CI run runs, for $GITHUB_OUTPUT, from `tools/graph plan` (docs/TESTING.md -> "CI").
#
#   tools/ci/plan.sh <name> all|none --shards N [--most-seconds S] --weights f
#   tools/ci/plan.sh <name> all|changed|none --tier all --shards 1 --procs P --budget S --weights f < changed paths
#   tools/ci/plan.sh --readers       # the tables below, for tools/ci/plan_test.sh
#   tools/ci/plan.sh --tables
#
# The first is the core tier's, for one runner: every test file, in N shards of about the same
# time by the weights file. It prints a GitHub matrix:
#
#   <name>=true|false             whether the runner has anything to run
#   <name>_matrix={"include":[…]} one entry per shard, `{"name":"1/2","tests":2700,"filters":
#                                 "-Dtest-filter=a_tests -Dtest-filter=b_tests …"}`
#
# With --most-seconds, a shard that would take longer than S by the weights gets one more beside it,
# so N is the fewest there are: a job that is cut off says nothing of the tests it never began.
#
# The second is one job's tests near a change, from both tiers, the nearest first: `changed` takes
# the test files that import or read a changed file, `all` every one (the change can reach any),
# and the graph as many of them as fit in S seconds for each of P processes:
#
#   <name>=true|false <name>_tests=<how many> <name>_filters=-Dtest-filter=…
#
# A shard whose words would not fit on a Windows command line gets one more beside it, so N is the
# fewest there are.
#
# On stderr: what the plan says, and what it leaves out, for the nightly run. A plan that cannot
# be made (a test file no filter finds) fails here, so the check fails with the graph's reason
# instead of leaving tests out. ZIGAME_CI_GRAPH runs another graph (tools/ci/plan_test.sh); jq
# comes with the runner.
set -euo pipefail
cd "$(dirname "$0")/../.."

# What the engine embeds from outside src/, which the graph follows no import to, and the test
# files that read it: <ERE over the whole path>  <test files>
readers='
^docs/[^/]+\.md$                      src/components/docs_tests.zig src/project/engine_docs_tests.zig src/project/agent_guide_tests.zig src/knowhow/knowhow_tests.zig src/knowhow/knowhow_lua_tests.zig src/web/download_tests.zig
^(THIRD_PARTY_NOTICES\.md|LICENSE)$   src/project/bundled_fonts_tests.zig src/package/notices_icons_tests.zig
^web/                                 src/package/web_tests.zig src/package/web_archive_tests.zig src/package/web_wasm_tests.zig src/web/faces_tests.zig src/web/download_tests.zig src/web/bridge_tests.zig
'
# The recorded picture of a list of words, and the list: it runs when the list changes, however many
# test files are as near. Too slow for the tables below: <ERE over the whole path>  <test files>
pictures='
^src/project/features\.zig$           src/editor/features_picture_tests.zig
'
if [ "${1:-}" = --readers ]; then
    echo "$readers$pictures"
    exit 0
fi

# The test files that hold a budget or a whole list over a table the engine is made of (recipes, the
# guide, features, components and their fields, reactions, settings, tools, commands). A row added
# anywhere can break one of them, and by imports they are far from it, so every change under src/ runs
# them: these take a few seconds together. A slow test file does not belong here: give its table test
# a file of its own.
#
# The second half reads all of src/ (every string is a glyph the fonts have, every submit is named, no
# file of a test is out of reach). Any file can break one, no import leads there, and the nearest tests
# fill the time before them: about 16 seconds of a job. tools/ci/plan_test.sh looks that a new one is in
# the list. `shell_word_tests` reads seven folders of src/, which is nearly as wide.
tables='
src/agent/allowlist_tests.zig
src/cli/args_new_commands_tests.zig
src/cli/args_tests.zig
src/cli/told_lines_tests.zig
src/components/docs_tests.zig
src/ecs/component_registry_tests.zig
src/ecs/world_revision_tests.zig
src/editor/feature_doors_tests.zig
src/editor/settings_table_tests.zig
src/editor/slash_commands_tests.zig
src/knowhow/help_tests.zig
src/ops/api/old_tools_tests.zig
src/ops/api/tool_table_tests.zig
src/project/agent_guide_tests.zig
src/project/agent_recipes_tests.zig
src/project/engine_docs_tests.zig
src/project/facts_tests.zig
src/project/features_tests.zig
src/schema/schema_tests.zig
src/agent/launch_scan_tests.zig
src/assets/fbx_vector_tests.zig
src/editor/chat_glyph_tests.zig
src/editor/pane_test_harness_scan_tests.zig
src/gpu/held_memory_names_tests.zig
src/gpu/picture_rule_scan_tests.zig
src/gpu/shared_device_scan_tests.zig
src/gpu/submit_scan_tests.zig
src/runtime/frame_steps_story_tests.zig
src/test_reachability_tests.zig
src/util/blocking_io_tests.zig
src/util/child_run_tests.zig
src/util/copy_file_tests.zig
src/util/folder_walk_tests.zig
src/util/libc_environ_tests.zig
src/util/shared_file_tests.zig
src/util/shell_word_tests.zig
src/util/staged_file_tests.zig
src/util/steady_memory_tests.zig
src/web/bridge_tests.zig
'
if [ "${1:-}" = --tables ]; then
    echo "$tables"
    exit 0
fi

name="${1:-}"
mode="${2:-}"
case "$mode" in all | changed | none) ;; *)
    echo "usage: tools/ci/plan.sh <name> all|changed|none [--shards N] [--most-seconds S] [--weights f] [--tier all --procs P --budget S] < paths" >&2
    exit 2
    ;;
esac
shift 2
options=()
near=false
shards=1
most_seconds=
while [ $# -gt 0 ]; do
    case "$1" in
    --tier) near=true; options+=("$1" "$2"); shift 2 ;;
    --most-seconds) most_seconds="$2"; shift 2 ;;
    --shards) shards="$2"; options+=("$1" "$2"); shift 2 ;;
    --weights | --budget | --procs) options+=("$1" "$2"); shift 2 ;;
    *) echo "tools/ci/plan.sh: unknown option $1" >&2; exit 2 ;;
    esac
done

nothing() {
    echo "$name: $1" >&2
    if [ "$near" = true ]; then
        printf '%s=false\n%s_tests=0\n%s_filters=\n' "$name" "$name" "$name"
    else
        printf '%s=false\n%s_matrix={"include":[]}\n' "$name" "$name"
    fi
    exit 0
}
[ "$mode" = none ] && nothing "nothing to run"

# The changed paths, as the graph takes them.
paths=()
also=()
engine=false
if [ "$near" = true ]; then
    while IFS= read -r path || [ -n "$path" ]; do
        path="${path%$'\r'}"
        [ -n "$path" ] || continue
        case "$path" in src/*) engine=true ;; esac
        while read -r re files; do
            if [ -n "$re" ] && [[ "$path" =~ $re ]]; then for file in $files; do also+=(--also "$file"); done; fi
        done <<< "$pictures"
        if [ "$mode" = all ]; then
            paths+=("$path")
            continue
        fi
        case "$path" in
        src/*) paths+=("$path") ;;
        *)
            while read -r re files; do
                # shellcheck disable=SC2206 # a list of paths, none with a space
                if [ -n "$re" ] && [[ "$path" =~ $re ]]; then paths+=($files); break; fi
            done <<< "$readers"
            ;;
        esac
    done
    [ "$mode" = all ] || [ "${#paths[@]}" -gt 0 ] || nothing "no test of the engine reads what this changes"
    if [ "$engine" = true ]; then
        for file in $tables; do also+=(--also "$file"); done
        echo "$name: with the tests of the engine's tables and those that read all of src/ (tools/ci/plan.sh --tables), which always run" >&2
    fi
fi

graph="${ZIGAME_CI_GRAPH:-tools/graph}"
if [ -n "$most_seconds" ]; then
    # What the graph has to say against a plan it can't make is said below.
    plan_of() { "$graph" plan --json ${options[@]+"${options[@]}"} --shards "$1" 2> /dev/null || true; }
    # Of the shards that another one can shorten: a test file is dealt whole.
    longest_of() { jq '[.shards[] | select(.files > 1) | .seconds] | max // 0' <<< "$1" || echo 0; }
    plan="$(plan_of "$shards")"
    longest="$(longest_of "$plan")"
    while [ "${longest:-0}" -gt "$most_seconds" ]; do
        shards=$((shards + 1))
        echo "$name: a shard would take $longest s of the $most_seconds a job has, so there are $shards" >&2
        plan="$(plan_of "$shards")"
        longest="$(longest_of "$plan")"
    done
    alone="$(jq '[.shards[].seconds] | max // 0' <<< "$plan" || echo 0)"
    if [ "${alone:-0}" -gt "$most_seconds" ]; then
        echo "::warning::$name: one test file alone takes $alone s by the weights, more than the $most_seconds a job has: split it" >&2
    fi
    options+=(--shards "$shards")
fi
# A graph that dies without a word (a binary built for another CPU) still leaves its exit code.
human="$("$graph" plan ${options[@]+"${options[@]}"} ${also[@]+"${also[@]}"} ${paths[@]+"${paths[@]}"} 2>&1)" || {
    code=$?
    echo "$human" >&2
    echo "tools/graph plan exited with $code" >&2
    echo "::error::tools/graph plan could not say which tests to run (above)" >&2
    exit 1
}
echo "$human" | sed "s/^/$name: /" | cut -c1-300 >&2
plan_json() { "$graph" plan --json ${options[@]+"${options[@]}"} ${also[@]+"${also[@]}"} ${paths[@]+"${paths[@]}"}; }
json="$(plan_json)"

if [ "$near" = true ]; then
    if [ "$(jq -r '.everything' <<< "$json")" = true ]; then
        jq -r '"::notice::This change can reach any test (\(.reason)): \(.shards | map(.files) | add // 0) of the \(.test_files) test files run here, the nearest and the quickest. To run everything before the merge: gh workflow run ci.yml --ref <branch>"' <<< "$json" >&2
    fi
    jq -r --arg name "$name" '
        (.shards | map(.filters) | add // []) as $words
        | "\($name)=\($words | length > 0)",
          "\($name)_tests=\(.shards | map(.tests) | add // 0)",
          "\($name)_filters=\($words | map("-Dtest-filter=" + .) | join(" "))"' <<< "$json"
    exit 0
fi

# Windows takes 32,767 characters on a command line, and `zig build` hands the words on beside paths
# of its own.
longest() { jq '[.shards[].filters | map(length + ("-Dtest-filter= " | length)) | add // 0] | max // 0' <<< "$json"; }
more="$(jq '.shards | length' <<< "$json")"
while [ "$(longest)" -gt 30000 ]; do
    more=$((more + 1))
    [ "$more" -le 16 ] || { echo "::error::$name: the words of one shard are too long for a command line, however many shards there are" >&2; exit 1; }
    echo "$name: the words of a shard take $(longest) characters of a command line, so there are $more shards" >&2
    options+=(--shards "$more")
    json="$(plan_json)"
done

matrix="$(jq -c '.shards as $shards | {include: [$shards | to_entries[] | {
    name: "\(.key + 1)/\($shards | length)",
    tests: .value.tests,
    filters: (.value.filters | map("-Dtest-filter=" + .) | join(" "))
}]}' <<< "$json")"
printf '%s=true\n%s_matrix=%s\n' "$name" "$name" "$matrix"
