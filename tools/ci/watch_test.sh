#!/usr/bin/env bash
# Tests for tools/watch.sh with a stand-in for the compiler: what `wait` answers after a save that passes,
# fails, does not compile or takes too long, and that `stop` leaves no process behind.
#
#   bash tools/ci/watch_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

repo="$(mktemp -d)"
mkdir -p "$repo/tools" "$repo/src"
cp tools/watch.sh "$repo/tools/"
# Builds when src/a.zig changed since the last build, as `zig build --watch` does: the file says how it goes.
cat > "$repo/tools/zig" <<'ZIG'
#!/usr/bin/env perl
$| = 1;
open(my $args, '>', 'args'); print $args "@ARGV\n"; close($args);
my $built = '';
while (1) {
    open(my $file, '<', 'src/a.zig'); my $now = <$file> // ''; close($file);
    if ($now ne $built) {
        $built = $now;
        if ($now eq 'fails') { print "error: 'a.test.sum' failed:\n       expected 3, found 2\nBuild Summary: 2/3 steps succeeded (1 failed); 1/2 tests passed (1 failed)\n" }
        elsif ($now eq 'typo') { print "src/a.zig:1:1: error: expected type 'u8'\nBuild Summary: 1/3 steps succeeded (1 failed)\n" }
        else {
            my $end = time + 6;
            while ($now eq 'slow' && time < $end) {}
            print "Build Summary: 3/3 steps succeeded; 2/2 tests passed\n";
        }
    }
    select(undef, undef, undef, 0.2);
}
ZIG
chmod +x "$repo/tools/zig"
trap '"$repo/tools/watch.sh" stop 2>/dev/null; rm -rf "$repo"' EXIT

passed=0
failed=0
# expect <name> <exit code> <words its output holds> <command...>
expect() {
    local name="$1" want="$2" words="$3" out code
    shift 3
    out="$("$@" 2>&1)"
    code=$?
    if [ "$code" = "$want" ] && [[ "$out" == *"$words"* ]]; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: exit $code (want $want), without \"$words\":"
        sed 's/^/  | /' <<< "$out" | tail -8
        failed=$((failed + 1))
    fi
}
save() { sleep 0.4; printf '%s' "$1" > "$repo/src/a.zig"; }

cd "$repo" || exit 2
expect "nothing runs" 3 "no watch runs" tools/watch.sh wait 2
expect "a step it does not know" 64 "tools/watch.sh start" tools/watch.sh start web x
expect "no filter" 64 "tools/watch.sh start" tools/watch.sh start test:core
save "passes"
tools/watch.sh start test:core a sum > start.out 2>&1 &
sleep 0.5
expect "the first build" 0 "2/2 tests passed" tools/watch.sh wait 20
expect "one at a time" 1 "a watch runs already" tools/watch.sh start test:core a
save "fails"
expect "a failing test, with what it said" 1 "expected 3, found 2" tools/watch.sh wait 20
save "typo"
expect "a compile error, with its place" 1 "src/a.zig:1:1: error" tools/watch.sh wait 20
save "slow"
expect "a build that takes longer than asked" 2 "still building" tools/watch.sh wait 2
expect "and then its result" 0 "2/2 tests passed" tools/watch.sh wait 20
expect "the filters reach the compiler" 0 "test:core -Dtest-filter=a -Dtest-filter=sum" cat args
zig_pid="$(pgrep -f "$repo/tools/zig|tools/zig build test:core -Dtest-filter=a -Dtest-filter=sum" | head -1)"
expect "stop" 0 "" tools/watch.sh stop
wait
if [ -n "$zig_pid" ] && kill -0 "$zig_pid" 2>/dev/null; then echo "FAIL stop left the compiler running"; failed=$((failed + 1)); else passed=$((passed + 1)); fi
expect "stopped" 3 "no watch runs" tools/watch.sh wait 2

echo "watch.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
