#!/usr/bin/env bash
# Tests for tools/watch.sh with a stand-in for the compiler: what `wait` answers after a save that passes,
# fails, does not compile or takes too long, and that `stop` leaves no process behind.
#
#   bash tools/ci/watch_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

repo="$(mktemp -d)"
mkdir -p "$repo/tools" "$repo/src" "$repo/vendor" "$repo/docs"
cp tools/watch.sh "$repo/tools/"
# Builds when src/a.zig changed since the last build, as `zig build --watch` does: the file says how it goes.
cat > "$repo/tools/zig" <<'ZIG'
#!/usr/bin/env perl
$| = 1;
if ($ARGV[0] eq '--where') { print "./found\n"; exit; }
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
printf '#!/bin/sh\ncat version\n' > "$repo/found"
chmod +x "$repo/tools/zig" "$repo/found"
echo 0.99.0-dev.7+abc.zigame.3.0123abcde > "$repo/version"
echo "the build" > "$repo/build.zig"; echo "int one;" > "$repo/vendor/one.c"; echo "# Testing" > "$repo/docs/TESTING.md"
trap 'for kind in "" program check; do "$repo/tools/watch.sh" stop $kind 2>/dev/null; done; rm -rf "$repo"' EXIT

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
expect "when a build ended, to the microsecond" 0 "" grep -qE '^@@done [0-9]+\.[0-9]{6}$' .zig-cache/watch/log
expect "one at a time" 1 "a watch runs already" tools/watch.sh start test:core a
save "fails"
expect "a failing test, with what it said" 1 "expected 3, found 2" tools/watch.sh wait 20
save "typo"
expect "a compile error, with its place" 1 "src/a.zig:1:1: error" tools/watch.sh wait 20
save "slow"
expect "a build that takes longer than asked" 2 "still building" tools/watch.sh wait 2
expect "and then its result" 0 "2/2 tests passed" tools/watch.sh wait 20
sleep 0.4
echo "x" > "$repo/src/b.zig"
expect "a file that nothing it builds reads" 4 "before src/b.zig was saved, and no build came after it: nothing this watch builds reads" tools/watch.sh wait 20
save "fails"
expect "and then one it reads" 1 "expected 3, found 2" tools/watch.sh wait 20
save "passes"
expect "the filters reach the compiler" 0 "test:core -Dtest-filter=a -Dtest-filter=sum" cat args

# What the compiler reads only at the start: the build script, C code; the docs go into the program as a copy.
echo "another build" > build.zig
expect "a changed build script" 5 "start this watch again (stop, then start): what it builds still has the old build.zig" tools/watch.sh wait 20
save "typo"
expect "a source file saved with it changes nothing" 5 "the old build.zig" tools/watch.sh wait 20
echo "the build" > build.zig
expect "changed back" 1 "src/a.zig:1:1: error" tools/watch.sh wait 20
save "passes"
echo "int two;" > vendor/one.c
expect "a changed C file" 5 "the old vendor/one.c" tools/watch.sh wait 20
mv vendor/one.c vendor/two.c
expect "a C file with another name" 5 "the old vendor/" tools/watch.sh wait 20
mv vendor/two.c vendor/one.c; echo "int one;" > vendor/one.c
save "passes "
echo "# Tests" > docs/TESTING.md
expect "a changed document fails nothing, and is named" 0 "the old docs/TESTING.md" tools/watch.sh wait 20
echo "# Testing" > docs/TESTING.md
save "passes"

# The program's watch and the check's, beside the tests'.
expect "a program takes no filter" 64 "tools/watch.sh start" tools/watch.sh start program a
expect "no program's watch yet" 3 "tools/watch.sh start program" tools/watch.sh wait program 2
tools/watch.sh start program > program.out 2>&1 &
sleep 0.5
expect "the program" 0 "3/3 steps succeeded" tools/watch.sh wait program 20
expect "its steps reach the compiler" 0 "build zigame game-template -fincremental" cat args
tools/watch.sh start check -Dtarget=x86_64-windows-gnu > check.out 2>&1 &
sleep 0.5
expect "the check" 0 "3/3 steps succeeded" tools/watch.sh wait check 20
expect "its target reaches the compiler" 0 "build check -Dtarget=x86_64-windows-gnu -fincremental" cat args
expect "one program's watch at a time" 1 "tools/watch.sh stop program ends it" tools/watch.sh start program
save "typo"
expect "a compile error in the program" 1 "src/a.zig:1:1: error" tools/watch.sh wait program 20
expect "and in the check" 1 "src/a.zig:1:1: error" tools/watch.sh wait check 20
expect "stop the program's watch" 0 "" tools/watch.sh stop program
expect "stop the check's" 0 "" tools/watch.sh stop check
expect "the program's watch is gone" 3 "no watch runs" tools/watch.sh wait program 2
save "passes"
expect "the tests' watch goes on" 0 "2/2 tests passed" tools/watch.sh wait 20

# This watch's own processes: by its command line another one's would be found too.
mapfile -t started < <(pgrep -P "$(cat .zig-cache/watch/pid)")
expect "stop" 0 "" tools/watch.sh stop
left=""
for pid in "${started[@]}"; do if kill -0 "$pid" 2>/dev/null; then left="$left $pid"; fi; done
wait
if [ "${#started[@]}" -gt 0 ] && [ -z "$left" ]; then passed=$((passed + 1)); else echo "FAIL stop left the compiler running:$left (of ${#started[@]})"; failed=$((failed + 1)); fi
expect "stopped" 3 "no watch runs" tools/watch.sh wait 2

# With the ordinary compiler, which can keep old code, `start` and every `wait` say so; with ours neither does.
expect "ours says nothing at the start" 1 "" grep -q "ordinary Zig" start.out
echo 0.99.0-dev.7+abc > version
tools/watch.sh start test:core a > start.out 2>&1 &
sleep 0.5
expect "the ordinary compiler" 0 "this is the ordinary Zig: after a struct or an enum changes its size" tools/watch.sh wait 20
expect "it is said at the start too" 0 "" grep -q "this is the ordinary Zig" start.out

# The script killed the hard way: its compiler runs on, until `stop` or the next `start`.
for next in stop start; do
    compiler="$(cat .zig-cache/watch/compiler)"
    kill -9 "$(cat .zig-cache/watch/pid)"; wait 2>/dev/null
    expect "its compiler runs on" 0 "" kill -0 "$compiler"
    if [ $next = stop ]; then expect "stop ends it" 0 "ran on: ended" tools/watch.sh stop
    else tools/watch.sh start test:core a > start.out 2>&1 & sleep 1.5; fi
    expect "$next ended it" 1 "" kill -0 "$compiler"
    [ $next = start ] || { tools/watch.sh start test:core a > start.out 2>&1 & sleep 0.5; }
done
tools/watch.sh stop; wait

# A build that ends in the same hundredth of a second as the save it answers.
sleep 30 &
echo $! > .zig-cache/watch/pid
perl -MTime::HiRes=utime -e 'utime(1700000000.006, 1700000000.006, @ARGV)' src src/* tools tools/*
printf 'Build Summary: 3/3 steps succeeded; 2/2 tests passed\n@@done 1700000000.008000\n' > .zig-cache/watch/log
expect "a result two milliseconds after the save" 0 "2/2 tests passed" tools/watch.sh wait 20
kill "$(cat .zig-cache/watch/pid)"; rm .zig-cache/watch/pid

echo "watch.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
