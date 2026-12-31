#!/usr/bin/env bash
# Tests for tools/ci/release_gate.sh, which lets a release be built only from a commit the whole
# GPU tier passed on. A small git history and a fake `gh` answer here. CI runs it before it trusts
# the script; run it locally after you change the script:
#
#   bash tools/ci/release_gate_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

passed=0
failed=0
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

# The fake gh answers from $scratch/runs-<sha> and $scratch/jobs-<run id>, printed as the real one
# prints them after its -q. After a look at the jobs it runs $scratch/next, once: what changes meanwhile.
cat > "$scratch/gh" << 'GH'
#!/usr/bin/env bash
here="$(dirname "$0")"
[ -f "$here/down" ] && exit 1
case "$*" in
*"/runs?head_sha="*)
    sha="$(sed 's/.*head_sha=\([0-9a-f]*\).*/\1/' <<< "$*")"
    cat "$here/runs-$sha" 2> /dev/null
    ;;
*"/jobs?"*)
    cat "$here/jobs-$(sed 's|.*/runs/\([0-9]*\)/jobs.*|\1|' <<< "$*")" 2> /dev/null
    if [ -f "$here/next" ]; then bash "$here/next"; rm "$here/next"; fi
    ;;
esac
exit 0
GH
chmod +x "$scratch/gh"

# base (the engine) <- mid (the engine) <- tip (the changelog alone)
git="git -C $scratch/repo -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null"
git init -q "$scratch/repo"
mkdir -p "$scratch/repo/src" "$scratch/repo/tools"
cp -r tools/ci "$scratch/repo/tools/ci"
commit() { # <file> <words>
    echo "$2" > "$scratch/repo/$1"
    $git add "$1"
    $git commit -q -m "$2"
    $git rev-parse HEAD
}
base="$(commit src/a.zig one)"
mid="$(commit src/a.zig two)"
tip="$(commit CHANGELOG.md three)"

gpu() { # <conclusion of part 3> [conclusion of the Windows set] [conclusion of the shaders' job]: a run's jobs
    local part
    printf 'changes\tsuccess\nubuntu-latest\tsuccess\n'
    for part in 1 2 4 5 6; do printf 'gpu ubuntu %s/6\tsuccess\n' "$part"; done
    [ "$1" = missing ] || printf 'gpu ubuntu 3/6\t%s\n' "$1"
    [ "${3:-success}" = missing ] || printf 'gpu ubuntu shaders\t%s\n' "${3:-success}"
    printf 'gpu windows own\t%s\n' "${2:-success}"
}
near() { # the jobs of main's run after a merge: the tests nearest the change, and the skipped tier
    printf 'changes\tsuccess\ntests near the change\tsuccess\ngpu ubuntu ${{ matrix.part }}\tskipped\ngpu windows ${{ matrix.part }}\tskipped\ngpu ubuntu shaders\tskipped\n'
}
clear_all() { rm -f "$scratch"/runs-* "$scratch"/jobs-* "$scratch/next" "$scratch/down"; }
gate() { # <commit>
    out="$(cd "$scratch/repo" && GITHUB_REPOSITORY=example/zigame ZIGAME_CI_GH="$scratch/gh" ZIGAME_CI_GATE_PAUSE=0 \
        ZIGAME_CI_GATE_MINUTES="${MINUTES:-1}" bash tools/ci/release_gate.sh "$1" 2>&1)"
    code=$?
}
check() { # <name> <wanted exit code> <words the output has>
    if [ "$code" = "$2" ] && grep -qF -- "$3" <<< "$out"; then
        passed=$((passed + 1))
    else
        echo "FAIL $1 (exit $code)"
        printf '%s\n' "$out" | head -5
        failed=$((failed + 1))
    fi
}
url=https://github.com/example/zigame/actions/runs

clear_all
printf '1 push completed %s/1\n2 schedule completed %s/2\n' $url $url > "$scratch/runs-$mid"
near > "$scratch/jobs-1"
gpu success > "$scratch/jobs-2"
gate "$mid"
check "every part of the tier passed: the release goes on" 0 "the whole GPU tier passed on $mid: $url/2"

gate "$tip"
check "a commit no test of the engine reads is answered for by the one before it" 0 "the whole GPU tier passed on $mid"

rm "$scratch/runs-$mid"
printf '1 push completed %s/1\n' $url > "$scratch/runs-$mid"
gate "$mid"
check "the few tests nearest a change are not the tier" 1 "the GPU tier never ran on $mid"
check "a refusal says how to run it" 1 "gh workflow run ci.yml --repo example/zigame --ref <the tag> -f gpu_only=true"
gate "$tip"
check "and a commit after it is refused too" 1 "the GPU tier never ran on $mid"

clear_all
printf '2 schedule completed %s/2\n' $url > "$scratch/runs-$mid"
gpu failure > "$scratch/jobs-2"
gate "$mid"
check "a part that failed" 1 "the GPU tier failed on $mid: $url/2"
gpu success failure > "$scratch/jobs-2"
gate "$mid"
check "the Windows set that failed" 1 "the GPU tier failed on $mid"
gpu success success failure > "$scratch/jobs-2"
gate "$mid"
check "a shader that Chrome refuses" 1 "the GPU tier failed on $mid"
gpu success success missing > "$scratch/jobs-2"
gate "$mid"
check "shaders that no Chrome was given" 1 "the GPU tier failed on $mid"
gpu success success skipped > "$scratch/jobs-2"
gate "$mid"
check "a tier that skipped them" 1 "the GPU tier failed on $mid"
gpu skipped > "$scratch/jobs-2"
gate "$mid"
check "a part that was skipped" 1 "the GPU tier failed on $mid"
gpu success skipped > "$scratch/jobs-2"
gate "$mid"
check "the Windows set that was skipped" 1 "the GPU tier failed on $mid"
gpu cancelled > "$scratch/jobs-2"
gate "$mid"
check "a part GitHub had no machine for did not pass" 1 "no release from $mid"
gpu missing > "$scratch/jobs-2"
gate "$mid"
check "a part that is not there did not pass" 1 "no release from $mid"

gpu failure > "$scratch/jobs-2"
printf '2 schedule completed %s/2\n3 workflow_dispatch completed %s/3\n' $url $url > "$scratch/runs-$mid"
gpu success > "$scratch/jobs-3"
gate "$mid"
check "a later run by hand that passed answers for a failed one" 0 "$url/3"

# A tag pushed right after the run by hand: it has begun and lists no GPU job yet.
clear_all
printf '2 workflow_dispatch in_progress %s/2\n' $url > "$scratch/runs-$mid"
printf 'changes\tgoing\n' > "$scratch/jobs-2"
{ declare -f gpu; echo "printf '2 workflow_dispatch completed $url/2\n' > '$scratch/runs-$mid'; gpu success > '$scratch/jobs-2'"; } > "$scratch/next"
gate "$mid"
check "it waits for a run that has only begun" 0 "the GPU tier is still running on $mid"
gpu going > "$scratch/jobs-2"
MINUTES=0 gate "$mid"
check "but not for ever" 1 "still going after 0 minutes"
printf '2 workflow_dispatch in_progress %s/2\n' $url > "$scratch/runs-$mid"
gpu success success missing > "$scratch/jobs-2"
MINUTES=0 gate "$mid"
check "the parts are over, and the shaders' job is not listed yet" 1 "still going after 0 minutes"

# GitHub lists a job only once what it waits for is over.
clear_all
printf '2 workflow_dispatch in_progress %s/2\n' $url > "$scratch/runs-$mid"
{ gpu success | grep -v '^gpu windows'; printf 'core windows 1/5\tgoing\n'; } > "$scratch/jobs-2"
MINUTES=0 gate "$mid"
check "Linux's parts and the shaders are over, and no Windows part is listed yet" 1 "still going after 0 minutes"
printf '2 workflow_dispatch completed %s/2\n' $url > "$scratch/runs-$mid"
gate "$mid"
check "a run that ended without a Windows part did not pass" 1 "the GPU tier failed on $mid"

touch "$scratch/down"
gate "$mid"
check "no answer is no release" 1 "GitHub did not list its CI runs"

echo "tools/ci/release_gate_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
