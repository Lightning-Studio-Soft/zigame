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
# --json) or $scratch/answer.txt, exiting $scratch/code.
cat > "$scratch/graph" << 'EOF'
#!/usr/bin/env bash
here="$(dirname "$0")"
printf '%s\n' "$*" >> "$here/args"
if [ "$2" = --json ]; then cat "$here/answer.json"; else cat "$here/answer.txt"; fi
exit "$(cat "$here/code")"
EOF
chmod +x "$scratch/graph"
printf '.{ .name = "png", .parse = parse }\n.{ .name = "png_chunks" }\n' > "$scratch/png_target.zig"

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
line() { printf '%s\n' "$out" | grep -qxF -- "$1"; }

two_shards='{"everything":true,"shards":[{"tests":3,"files":2,"filters":["a_tests","net.wire_tests.test"]},{"tests":2,"files":1,"filters":["b_tests"]}],"fuzz_targets":["x"],"fuzz_total":1,"unfindable":[]}'

# A graph that dies without a word (a binary built for another CPU stops on an instruction
# this one lacks): the error names its exit code, so the log is never empty.
answer 132 '{}'
: > "$scratch/answer.txt"
run $'src/image/png.zig\n' linux changed
check "a graph that dies silently is named with its exit code" "$(! [ "$code" = 0 ] && grep -qF "tools/graph plan exited with 132" "$scratch/stderr"; echo $?)"

answer 0 "$two_shards"
run "" linux none
check "none runs nothing and asks the graph nothing" "$(line linux=false && line 'linux_matrix={"include":[]}' && line linux_fuzz= && [ "$code" = 0 ] && [ ! -s "$scratch/args" ]; echo $?)"

answer 0 "$two_shards"
run "" linux all --shards 2 --shard-tests 500
check "all asks for every test file, in at most --shards shards of --shard-tests" "$(grep -qxF -- "plan --json --shards 2 --shard-tests 500" "$scratch/args" && [ "$code" = 0 ]; echo $?)"
check "each shard's words become -Dtest-filter flags, and the rest is one more entry" "$(line linux=true && line 'linux_matrix={"include":[{"name":"1/2","kind":"core","tests":3,"filters":"-Dtest-filter=a_tests -Dtest-filter=net.wire_tests.test"},{"name":"2/2","kind":"core","tests":2,"filters":"-Dtest-filter=b_tests"},{"name":"rest","kind":"rest","tests":0,"filters":""}]}'; echo $?)"
check "a plan of everything fuzzes every target" "$(line linux_fuzz=all; echo $?)"
check "the plan's own words go to the log, named by the runner" "$(grep -qF "linux: plan: the fake graph's words" "$scratch/stderr"; echo $?)"

answer 0 "{\"everything\":false,\"shards\":[{\"tests\":1,\"files\":1,\"filters\":[\"png_tests\"]}],\"fuzz_targets\":[\"$scratch/png_target.zig\"],\"fuzz_total\":2,\"unfindable\":[]}"
run $'src/image/png.zig\ndocs/RENDERING.md\r\nsrc/shaders/sky.wgsl\n' windows changed --shards 5
check "changed hands the graph the paths under src/ only" "$(grep -qxF -- "plan --json --shards 5 --shard-tests 1 src/image/png.zig src/shaders/sky.wgsl" "$scratch/args"; echo $?)"
check "a target file's names are the targets to fuzz" "$(line 'windows_fuzz=png png_chunks' && line windows=true; echo $?)"

# ci.yml plans the Mac's shards as it plans the other two runners': its outputs carry its name.
answer 0 "$two_shards"
run $'src/package/mac_app.zig\n' macos changed --shards 2 --shard-tests 2700
check "the Mac's plan is named macos, with the same shards and the rest" "$(line macos=true && line 'macos_matrix={"include":[{"name":"1/2","kind":"core","tests":3,"filters":"-Dtest-filter=a_tests -Dtest-filter=net.wire_tests.test"},{"name":"2/2","kind":"core","tests":2,"filters":"-Dtest-filter=b_tests"},{"name":"rest","kind":"rest","tests":0,"filters":""}]}' && grep -qxF -- "plan --json --shards 2 --shard-tests 2700 src/package/mac_app.zig" "$scratch/args"; echo $?)"
run "" macos none
check "a change the Mac need not test runs nothing there" "$(line macos=false && line 'macos_matrix={"include":[]}'; echo $?)"

answer 0 '{"everything":false,"shards":[],"fuzz_targets":[],"fuzz_total":2,"unfindable":[]}'
run $'src/editor/menu.zig\n' linux changed
check "a change no test file imports still runs the rest, and no shard" "$(line 'linux_matrix={"include":[{"name":"rest","kind":"rest","tests":0,"filters":""}]}' && line linux_fuzz= && line linux=true; echo $?)"

answer 0 "{\"everything\":false,\"shards\":[],\"fuzz_targets\":[\"$scratch/png_target.zig\"],\"fuzz_total\":1,\"unfindable\":[]}"
run $'src/util/span.zig\n' linux changed
check "a change every target imports fuzzes them all" "$(line linux_fuzz=all; echo $?)"

# Before a merge the GPU tier gives the test files nearest the change that fit.
answer 0 '{"everything":false,"shards":[{"tests":3,"files":2,"seconds":190,"filters":["culling_tests","gpu.wire_tests.test"]},{"tests":1,"files":1,"seconds":80,"filters":["climb_tests"]}],"left_out":["src/editor/gate16_tests.zig"],"fuzz_targets":[],"fuzz_total":0,"unfindable":[]}'
run $'src/gpu/culling.zig\ndocs/RENDERING.md\n' affected changed --shards 2 --tier engine --weights w.tsv --procs 4 --budget 200
check "the GPU tier's plan is asked for with its weights and its budget" "$(grep -qxF -- "plan --json --shards 2 --shard-tests 1 --tier engine --weights w.tsv --procs 4 --budget 200 src/gpu/culling.zig" "$scratch/args"; echo $?)"
check "its entries are of the kind gpu, with no rest and no fuzz target" "$(line affected=true && line 'affected_matrix={"include":[{"name":"1/2","kind":"gpu","tests":3,"filters":"-Dtest-filter=culling_tests -Dtest-filter=gpu.wire_tests.test"},{"name":"2/2","kind":"gpu","tests":1,"filters":"-Dtest-filter=climb_tests"}]}' && line affected_fuzz=; echo $?)"
answer 0 '{"everything":false,"shards":[],"left_out":[],"fuzz_targets":[],"fuzz_total":0,"unfindable":[]}'
run $'src/net/wire.zig\n' affected changed --tier engine --budget 200
check "a change no GPU test imports has no GPU job" "$(line affected=false && line 'affected_matrix={"include":[]}' && [ "$code" = 0 ]; echo $?)"

answer 1 '{}'
run $'src/lazy_host.zig\n' linux changed
check "a plan the graph refuses fails, with its words and an error line" "$(! [ "$code" = 0 ] && grep -qF "plan: the fake graph's words" "$scratch/stderr" && grep -qF "::error::tools/graph plan could not split the core tier" "$scratch/stderr" && [ -z "$out" ]; echo $?)"

answer 0 "$two_shards"
run $'docs/EDITOR.md\n' linux changed
check "changed with nothing under src/ is a mistake in the workflow" "$([ "$code" = 2 ] && echo 0 || echo 1)"

run "" linux sometimes
check "an unknown mode is a usage error" "$([ "$code" = 2 ] && echo 0 || echo 1)"

echo "tools/ci/plan_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
