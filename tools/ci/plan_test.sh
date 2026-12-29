#!/usr/bin/env bash
# Tests for tools/ci/plan.sh, which turns `tools/graph plan` into a runner's matrix. A fake graph
# answers here (the graph's own tests are tools/code_graph/plan_tests.zig). CI runs it before
# it trusts the script; run it locally after you change the script:
#
#   bash tools/ci/plan_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
command -v jq > /dev/null || { echo "tools/ci/plan_test.sh: needs jq"; exit 2; }

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# The fake graph: it writes its arguments down and answers from $scratch/answer.json (with
# --json; $scratch/answer-<N>.json when that is there and N shards are asked for) or
# $scratch/answer.txt, exiting $scratch/code.
cat > "$scratch/graph" << 'EOF'
#!/usr/bin/env bash
here="$(dirname "$0")"
printf '%s\n' "$*" >> "$here/args"
shards="$(grep -oE -- '--shards [0-9]+' <<< "$*" | tail -n 1)"
if [ "$2" = --json ]; then cat "$here/answer-${shards#--shards }.json" 2> /dev/null || cat "$here/answer.json"; else cat "$here/answer.txt"; fi
exit "$(cat "$here/code")"
EOF
chmod +x "$scratch/graph"

# answer <code> <json>: what the fake graph says next.
answer() {
    echo "$1" > "$scratch/code"
    echo "$2" > "$scratch/answer.json"
    echo "plan: the fake graph's words" > "$scratch/answer.txt"
    : > "$scratch/args"
}

# run <stdin> <args...>: plan.sh's output in $out, its exit code in $code.
run() {
    local input="$1"
    shift
    out="$(printf '%s' "$input" | ZIGAME_CI_GRAPH="$scratch/graph" bash tools/ci/plan.sh "$@" 2> "$scratch/stderr")"
    code=$?
}

check() { # <name> <condition result>
    if [ "$2" = 0 ]; then
        passed=$((passed + 1))
    else
        echo "FAIL $1"
        echo "  out:    $out" | cut -c1-400
        echo "  stderr: $(head -5 "$scratch/stderr")"
        echo "  graph:  $(cat "$scratch/args" 2> /dev/null)"
        failed=$((failed + 1))
    fi
}
line() { grep -qxF -- "$1" <<< "$out"; }

two_shards='{"everything":true,"reason":"no changed file was given","test_files":6,"shards":[{"tests":3,"files":2,"filters":["a_tests","net.wire_tests.test"]},{"tests":2,"files":1,"filters":["b_tests"]}],"unfindable":[]}'

# A graph that dies without a word (a binary built for another CPU stops on an instruction
# this one lacks): the error names its exit code, so the log is never empty.
answer 132 '{}'
: > "$scratch/answer.txt"
run "" linux all
check "a graph that dies silently is named with its exit code" "$(! [ "$code" = 0 ] && grep -qF "tools/graph plan exited with 132" "$scratch/stderr"; echo $?)"

# The core tier's shards, one matrix a runner: the nightly run's.
answer 0 "$two_shards"
run "" linux none
check "none runs nothing and asks the graph nothing" "$(line linux=false && line 'linux_matrix={"include":[]}' && [ "$code" = 0 ] && [ ! -s "$scratch/args" ]; echo $?)"

answer 0 "$two_shards"
run "" macos all --shards 2 --weights w.tsv
check "all asks for every test file, in --shards shards by the weights" "$(grep -qxF -- "plan --json --shards 2 --weights w.tsv" "$scratch/args" && [ "$code" = 0 ]; echo $?)"
check "each shard is an entry, and its words are -Dtest-filter flags" "$(line macos=true && line 'macos_matrix={"include":[{"name":"1/2","tests":3,"filters":"-Dtest-filter=a_tests -Dtest-filter=net.wire_tests.test"},{"name":"2/2","tests":2,"filters":"-Dtest-filter=b_tests"}]}'; echo $?)"
check "the plan's own words go to the log, named by the runner" "$(grep -qF "macos: plan: the fake graph's words" "$scratch/stderr"; echo $?)"

# As many files as Windows can't be given on one command line (32,767 characters with zig's own).
words() { jq -nc --argjson files "$1" '[range($files) | "a_test_file_of_\(1000 + .)_tests"]'; }
shards() { jq -nc --argjson words "$1" --argjson shards "$2" '{everything: true, shards: [range($shards) | {tests: 1, files: 1, filters: $words}]}'; }
answer 0 "$(shards "$(words 760)" 2)"
shards "$(words 507)" 3 > "$scratch/answer-3.json"
run "" windows all --shards 2 --weights w.tsv
check "words too long for a command line get another shard, not a failure" "$([ "$code" = 0 ] && [ "$(sed -n 's/^windows_matrix=//p' <<< "$out" | jq -r '.include | map(.name) | join(" ")')" = "1/3 2/3 3/3" ]; echo $?)"
check "and the log says why" "$(grep -qF "characters of a command line, so there are 3 shards" "$scratch/stderr"; echo $?)"
rm "$scratch/answer-3.json"
run "" windows all --shards 2 --weights w.tsv
check "words that never fit end with an error, not in a loop" "$(! [ "$code" = 0 ] && grep -qF "::error::windows" "$scratch/stderr"; echo $?)"

# The tests near a change: one job's words, nearest first, from both tiers.
near=(--tier all --shards 1 --procs 4 --budget 120 --weights w.tsv)
tables="$(bash tools/ci/plan.sh --tables | xargs)"
also="$(bash tools/ci/plan.sh --tables | grep '^src/' | sed 's/^/--also /' | xargs)"
answer 0 '{"everything":false,"reason":"2 changed files reach 9 of 40 test files","test_files":40,"shards":[{"tests":4,"files":3,"seconds":80,"filters":["png_tests","gpu.sky_tests.test","sky_look_tests"]}],"left_out":["src/editor/gate16_tests.zig"],"unfindable":[]}'
run $'src/image/png.zig\ntools/changelog/main.zig\r\nsrc/shaders/sky.wgsl\n' near changed "${near[@]}"
check "changed hands the graph the paths under src/, with the budget, and the tests of the engine's tables as ones that always run" "$(grep -qxF -- "plan --json --tier all --shards 1 --procs 4 --budget 120 --weights w.tsv $also src/image/png.zig src/shaders/sky.wgsl" "$scratch/args"; echo $?)"
check "one shard's words are the job's, in the graph's order" "$(line near=true && line near_tests=4 && line 'near_filters=-Dtest-filter=png_tests -Dtest-filter=gpu.sky_tests.test -Dtest-filter=sky_look_tests' && [ "$code" = 0 ]; echo $?)"
check "a change the graph can follow gets no notice" "$(! grep -qF "::notice" "$scratch/stderr"; echo $?)"

answer 0 '{"everything":false,"shards":[],"left_out":[],"unfindable":[]}'
run $'src/net/wire.zig\n' near changed "${near[@]}"
check "a change no test file imports runs nothing" "$(line near=false && line near_tests=0 && line near_filters= && [ "$code" = 0 ]; echo $?)"

# A recorded picture of a list of words comes with that list, near or not.
answer 0 '{"everything":false,"shards":[{"tests":1,"files":1,"filters":["features_picture_tests"]}],"left_out":[],"unfindable":[]}'
: > "$scratch/args"
run $'src/image/png.zig\n' near changed "${near[@]}"
check "a change elsewhere brings no picture of the features" "$(! grep -qF -- "features_picture_tests" "$scratch/args"; echo $?)"
for how in changed all; do
    : > "$scratch/args"
    run $'src/image/png.zig\nsrc/project/features.zig\n' near "$how" "${near[@]}"
    check "a change to the features' words brings their picture ($how)" "$(grep -qF -- "--also src/editor/features_picture_tests.zig" "$scratch/args"; echo $?)"
done

# What the engine embeds from outside src/ is no import the graph sees.
answer 0 '{"everything":false,"shards":[{"tests":1,"files":1,"filters":["engine_docs_tests"]}],"left_out":[],"unfindable":[]}'
run $'docs/EDITOR.md\ndocs/media/icon.png\n' near changed "${near[@]}"
check "a doc stands for the test files that read it" "$(grep -qF -- " src/project/engine_docs_tests.zig" "$scratch/args" && ! grep -qF -- "docs/" "$scratch/args" && line near=true; echo $?)"
check "a doc brings no test of the engine's tables that does not read it" "$(! grep -qF -- "agent_recipes_tests" "$scratch/args"; echo $?)"
run $'web/page.zig\nsrc/image/png.zig\n' near changed "${near[@]}"
check "the web page stands for its own, beside what else changed" "$(grep -qF -- " src/package/web_tests.zig" "$scratch/args" && grep -qF -- " src/image/png.zig" "$scratch/args"; echo $?)"
: > "$scratch/args"
run $'README.md\ntools/changelog/main.zig\n' near changed "${near[@]}"
check "a change no test of the engine reads asks the graph nothing" "$(line near=false && [ ! -s "$scratch/args" ] && [ "$code" = 0 ]; echo $?)"

# One that can reach any test: what fits, and the way to run the rest.
answer 0 '{"everything":true,"reason":"build.zig is not Zig source under src/ that the graph follows","test_files":900,"shards":[{"tests":50,"files":40,"filters":["a_tests"]}],"left_out":["src/b_tests.zig"],"unfindable":[]}'
run $'build.zig\nsrc/image/png.zig\nassets/fonts/bundled.zig\n' near all "${near[@]}"
check "all with a budget names every path, so the near ones still come first" "$(grep -qxF -- "plan --json --tier all --shards 1 --procs 4 --budget 120 --weights w.tsv $also build.zig src/image/png.zig assets/fonts/bundled.zig" "$scratch/args"; echo $?)"
check "and says how many test files ran, and the command that runs everything" "$(grep -qF "::notice::" "$scratch/stderr" && grep -qF "40 of the 900 test files" "$scratch/stderr" && grep -qF "gh workflow run ci.yml --ref" "$scratch/stderr"; echo $?)"

answer 1 '{}'
run $'src/lazy_host.zig\n' near changed "${near[@]}"
check "a plan the graph refuses fails, with its words and an error line" "$(! [ "$code" = 0 ] && grep -qF "plan: the fake graph's words" "$scratch/stderr" && grep -qF "::error::tools/graph plan could not" "$scratch/stderr" && [ -z "$out" ]; echo $?)"

run "" linux sometimes
check "an unknown mode is a usage error" "$([ "$code" = 2 ] && echo 0 || echo 1)"

# A job that is cut off says nothing of the tests it never began.
taking() { # <seconds of each shard, "/1" behind them for one test file alone>...
    printf '"%s"\n' "$@" | jq -sc '{everything: true, shards: map(split("/") | {tests: 1, files: (.[1] // "2" | tonumber), seconds: (.[0] | tonumber), filters: ["a_tests"]})}'
}
# How many entries the last run's matrix has.
dealt() { sed -n 's/^windows_matrix=//p' <<< "$out" | jq '.include | length'; }
answer 0 "$(taking 3951 3950)"
taking 2634 2634 2633 > "$scratch/answer-3.json"
run "" windows all --shards 2 --most-seconds 2800 --weights w.tsv
check "shards that would take longer than a job has get another beside them" "$([ "$code" = 0 ] && [ "$(sed -n 's/^windows_matrix=//p' <<< "$out" | jq -r '.include | map(.name) | join(" ")')" = "1/3 2/3 3/3" ]; echo $?)"
check "and the log says why there are more" "$(grep -qF "windows: a shard would take 3951 s of the 2800 a job has, so there are 3" "$scratch/stderr"; echo $?)"
run "" windows all --shards 2 --most-seconds 4000 --weights w.tsv
check "shards that end in time stay as many as they are" "$([ "$code" = 0 ] && [ "$(dealt)" = 2 ]; echo $?)"
answer 0 "$(taking 2900/1 2850)"
taking 2900/1 1425 1425 > "$scratch/answer-3.json"
run "" windows all --shards 2 --most-seconds 2800 --weights w.tsv
check "a file that alone takes longer is told, and the others still get as many shards as they need" "$([ "$code" = 0 ] && grep -qF "::warning::windows: one test file alone takes 2900 s" "$scratch/stderr" && [ "$(dealt)" = 3 ]; echo $?)"
# Four files of 2,000 s: a third shard leaves two of them together, the fourth parts them.
answer 0 "$(taking 4000 4000)"
taking 4000 2000/1 2000/1 > "$scratch/answer-3.json"
taking 2000/1 2000/1 2000/1 2000/1 > "$scratch/answer-4.json"
run "" windows all --shards 2 --most-seconds 2800 --weights w.tsv
check "one more shard that shortens nothing yet is not the last" "$([ "$code" = 0 ] && ! grep -qF "::warning::" "$scratch/stderr" && [ "$(dealt)" = 4 ]; echo $?)"
rm "$scratch"/answer-[34].json
answer 1 ''
run "" windows all --shards 2 --most-seconds 2800 --weights w.tsv
check "a plan the graph refuses fails with its words where a job has a time, too" "$(! [ "$code" = 0 ] && grep -qF "the fake graph's words" "$scratch/stderr" && grep -qF "::error::" "$scratch/stderr"; echo $?)"

# The two tables: every test file they name is there.
while read -r file; do
    check "$file, which tools/ci/plan.sh names, exists" "$([ -f "$file" ]; echo $?)"
done < <({ bash tools/ci/plan.sh --readers; bash tools/ci/plan.sh --tables; } | tr ' ' '\n' | grep '^src/' | sort -u)
check "the table of what is embedded names some" "$(grep -q 'src/' <<< "$(bash tools/ci/plan.sh --readers)"; echo $?)"
check "a new reaction, setting or feature runs the recipes' budgets" "$(grep -qw 'src/project/agent_recipes_tests.zig' <<< "$tables"; echo $?)"

# A test that reads all of src/ can fail for a change to any file, and no import leads the graph to it.
scans=0
while read -r file; do
    scans=$((scans + 1))
    check "$file reads all of src/, so it always runs (put it into the tables of tools/ci/plan.sh)" "$(grep -qwF -- "$file" <<< "$tables"; echo $?)"
done < <(grep -rlE 'openDir\([^"]*"src",|sep_str \+\+ "src";|\{ "src", "game" \}' src --include='*_tests.zig' | sort)
check "the search for tests that read all of src/ finds them" "$([ "$scans" -ge 17 ]; echo $?)"

# zig build runs one step fewer than the machine has cores unless it is told, and a job has a shard a core
# (four on Linux and Windows, three on a Mac): the last shard then begins when another has ended. The times
# say which test a job was in that ran out of its own, and what the weights are remade from.
core="$(grep -F 'zig build test:core --summary' .github/workflows/ci.yml)"
check "each system's core tests have a job" "$([ "$(wc -l <<< "$core")" = 3 ]; echo $?)"
while read -r line; do
    name="$(grep -oE 'slow-tests-[a-z]+' <<< "$line")"
    check "the core tests dealt by $name run all their shards at once" "$(grep -qE -- '-j4 -Dtest-jobs=4 |-j"\$\(sysctl -n hw\.ncpu\)" ' <<< "$line"; echo $?)"
    check "the core tests dealt by $name write their times" "$(grep -qF -- '-Dtest-times="$RUNNER_TEMP/test-times"' <<< "$line"; echo $?)"
    check "the core tests dealt by $name get as many jobs as end in time" "$(grep -qE -- '"\$CORE" --shards 2 --most-seconds [0-9]+ ' <<< "$(grep -F "\$${name#slow-tests-}" .github/workflows/ci.yml)"; echo $?)"
done <<< "$core"

echo "tools/ci/plan_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
