#!/usr/bin/env bash
# One runner's share of the core tier, as a GitHub matrix (docs/TESTING.md -> "CI").
#
#   tools/ci/plan.sh <name> all|changed|none [--shards N] [--shard-tests M] < changed paths
#
# `all` runs every test file of the core tier; `changed` the ones that import a changed file
# under src/ at any depth (`tools/graph plan`); `none` nothing. The tests are split into shards
# of about the same number of tests: as many as hold M each, up to N. Prints, for $GITHUB_OUTPUT:
#
#   <name>=true|false             whether the runner has anything to run
#   <name>_matrix={"include":[…]} one entry per shard, `{"name":"1/4","kind":"core","filters":
#                                 "-Dtest-filter=a_tests -Dtest-filter=b_tests …"}`, and one
#                                 `{"name":"rest","kind":"rest"}` for `zig build test:rest`
#   <name>_fuzz=all|<targets>     the fuzz targets (by `.name`) whose files import a changed file,
#                                 or `all` when that is every one
#
# On stderr: what the plan says. A plan that cannot be made (a test file no filter finds) fails
# here, so the check fails with the graph's reason instead of leaving tests out.
# ZIGAME_CI_GRAPH runs another graph (tools/ci/plan_test.sh); jq comes with the runner.
set -euo pipefail
cd "$(dirname "$0")/../.."

name="${1:-}"
mode="${2:-}"
case "$mode" in all | changed | none) ;; *)
    echo "usage: tools/ci/plan.sh <name> all|changed|none [--shards N] [--shard-tests M] < paths" >&2
    exit 2
    ;;
esac
shift 2
shards=4
shard_tests=1
while [ $# -gt 0 ]; do
    case "$1" in
    --shards) shards="$2"; shift 2 ;;
    --shard-tests) shard_tests="$2"; shift 2 ;;
    *) echo "tools/ci/plan.sh: unknown option $1" >&2; exit 2 ;;
    esac
done

if [ "$mode" = none ]; then
    echo "$name: nothing to run" >&2
    printf '%s=false\n%s_matrix={"include":[]}\n%s_fuzz=\n' "$name" "$name" "$name"
    exit 0
fi

paths=()
if [ "$mode" = changed ]; then
    while IFS= read -r path || [ -n "$path" ]; do
        path="${path%$'\r'}"
        case "$path" in src/*) paths+=("$path") ;; esac
    done
    if [ "${#paths[@]}" = 0 ]; then
        echo "tools/ci/plan.sh: \`changed\` with no changed path under src/" >&2
        exit 2
    fi
fi

graph="${ZIGAME_CI_GRAPH:-tools/graph}"
# A graph that dies without a word (a binary built for another CPU) still leaves its exit code.
human="$("$graph" plan --shards "$shards" --shard-tests "$shard_tests" ${paths[@]+"${paths[@]}"} 2>&1)" || {
    code=$?
    echo "$human" >&2
    echo "tools/graph plan exited with $code" >&2
    echo "::error::tools/graph plan could not split the core tier (above)" >&2
    exit 1
}
echo "$human" | sed "s/^/$name: /" | cut -c1-300 >&2
json="$("$graph" plan --json --shards "$shards" --shard-tests "$shard_tests" ${paths[@]+"${paths[@]}"})"

matrix="$(jq -c '.shards as $shards | {include: (
    [$shards | to_entries[] | {
        name: "\(.key + 1)/\($shards | length)",
        kind: "core",
        tests: .value.tests,
        filters: (.value.filters | map("-Dtest-filter=" + .) | join(" "))
    }] + [{name: "rest", kind: "rest", tests: 0, filters: ""}]
)}' <<< "$json")"

if [ "$(jq -r '.everything or (.fuzz_targets | length) == .fuzz_total' <<< "$json")" = true ]; then
    fuzz=all
else
    fuzz=""
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        for target in $(grep -oE '\.name = "[a-z0-9_]+"' "$file" | cut -d'"' -f2); do
            fuzz="${fuzz:+$fuzz }$target"
        done
    done < <(jq -r '.fuzz_targets[]' <<< "$json")
fi

printf '%s=true\n%s_matrix=%s\n%s_fuzz=%s\n' "$name" "$name" "$matrix" "$name" "$fuzz"
