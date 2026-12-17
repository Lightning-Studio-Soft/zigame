#!/usr/bin/env bash
# Tests for tools/graph's choice of binary: ZIGAME_GRAPH_CPU (CI sets baseline) picks the one
# built for that CPU, even when one for this CPU is fresh. A fake tools/zig "builds" a script
# that says which CPU it was built for; the wrapper runs in a copy of the tree's layout.
#
#   bash tools/ci/graph_cpu_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
wrapper="${ZIGAME_CI_GRAPH_WRAPPER:-tools/graph}"

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

mkdir -p "$scratch/tools/code_graph" "$scratch/lib/std"
cp "$wrapper" "$scratch/tools/graph"
echo "0.0.0-test" > "$scratch/.zigversion"
echo "pub fn main() void {}" > "$scratch/tools/code_graph/main.zig"
# The fake compiler: `--where` names a zig beside lib/std; `build-exe … -mcpu=X …
# -femit-bin=OUT` writes a binary that prints "built for X".
cat > "$scratch/tools/zig" << 'EOF'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$1" = --where ]; then echo "$here/lib/zig"; exit 0; fi
cpu=""
for arg in "$@"; do
    case "$arg" in
    -mcpu=*) cpu="${arg#-mcpu=}" ;;
    -femit-bin=*) out="${arg#-femit-bin=}" ;;
    esac
done
printf '#!/usr/bin/env bash\necho "built for %s"\n' "$cpu" > "$out"
chmod +x "$out"
EOF
chmod +x "$scratch/tools/zig" "$scratch/tools/graph"

check() { # <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        echo "FAIL $1"
        echo "  expected: $2"
        echo "  got:      $3"
    fi
}

graph() { "$scratch/tools/graph" plan 2> /dev/null; }

check "with no CPU named, the binary is built for this one" "built for native" "$(unset ZIGAME_GRAPH_CPU; graph)"
check "a CPU named after a fresh native build picks a binary built for it" "built for baseline" "$(ZIGAME_GRAPH_CPU=baseline graph)"
check "and back again" "built for native" "$(unset ZIGAME_GRAPH_CPU; graph)"

echo "tools/ci/graph_cpu_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
