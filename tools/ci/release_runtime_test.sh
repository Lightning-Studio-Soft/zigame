#!/usr/bin/env bash
# Tests for release.yml's runtime jobs. Each pin entry, `{"target","asset","size","sha256"}`, is
# JSON with the asset's real size and SHA-256, whatever its path holds. A Windows runner's
# RUNNER_TEMP is a path with backslashes; GNU sha256sum given such a name starts its line with
# "\", and the entry that kept it ("sha256":"\45b2…") was not JSON, so `runtimes.json` failed to
# assemble. The steps are taken out of the workflow and run here as written, with a RUNNER_TEMP
# like Windows' (docs/PACKAGING.md -> "The engine's release").
#
#   bash tools/ci/release_runtime_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
root="$PWD"
workflow="$root/.github/workflows/release.yml"

passed=0
failed=0
pass() { passed=$((passed + 1)); }
fail() {
    echo "FAIL $1"
    failed=$((failed + 1))
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if command -v sha256sum >/dev/null; then
    digest() { sha256sum < "$1" | cut -d' ' -f1; }
else
    digest() { shasum -a 256 < "$1" | cut -d' ' -f1; }
fi

# step <name>: the `run: |` body of the workflow step called <name>, de-indented.
step() {
    awk -v name="- name: $1" '
        index($0, name) { found = 1; next }
        found && /^ *run: \|/ { body = 1; match($0, /^ */); indent = RLENGTH + 2; next }
        body && /[^ ]/ { match($0, /^ */); if (RLENGTH < indent) exit }
        body { print substr($0, indent + 1) }
    ' "$workflow"
}

# entry_ok <name> <pin file> <target> <asset> <asset file>
entry_ok() {
    local name="$1" pin="$2" want
    if [ ! -f "$pin" ]; then
        fail "$name: no pin entry was written"
        return
    fi
    want="{\"target\":\"$3\",\"asset\":\"$4\",\"size\":$(wc -c < "$5" | tr -d '[:space:]'),\"sha256\":\"$(digest "$5")\"}"
    if [ "$(cat "$pin")" = "$want" ]; then pass; else fail "$name: wrote $(cat "$pin"); want $want"; fi
}

# A Windows runner's RUNNER_TEMP, under a scratch folder.
temp="$work/D:\\a\\_temp"
mkdir -p "$temp"

# The runtime's entry, as the Windows job makes it.
runtime="$(step "Stage the asset and its pin entry")"
if [ -z "$runtime" ]; then
    fail "release.yml has a step \"Stage the asset and its pin entry\""
else
    mkdir -p "$work/runtime/zig-out/bin"
    printf 'a windows runtime\n' > "$work/runtime/zig-out/bin/zigame.exe"
    script="${runtime//\$\{\{ matrix.binary \}\}/zigame.exe}"
    script="${script//\$\{\{ matrix.asset \}\}/zigame-windows-x86_64.exe}"
    script="${script//\$\{\{ matrix.target \}\}/windows-x86_64}"
    (cd "$work/runtime" && RUNNER_TEMP="$temp" bash -c "$script") > /dev/null 2>&1
    entry_ok "the runtime under a Windows RUNNER_TEMP" "$temp/pin/windows-x86_64.json" \
        windows-x86_64 zigame-windows-x86_64.exe "$work/runtime/zig-out/bin/zigame.exe"
fi

# The browser module's and the engine archive's entries.
web="$(step "Stage the module, the engine archive and their pin entries")"
if [ -z "$web" ]; then
    fail "release.yml has a step \"Stage the module, the engine archive and their pin entries\""
else
    mkdir -p "$work/web/zig-out/web"
    printf 'a module\n' > "$work/web/zig-out/web/zigame.wasm"
    printf 'an archive\n' > "$work/web/zig-out/web/libzigame-web.a"
    (cd "$work/web" && RUNNER_TEMP="$temp" bash -c "$web") > /dev/null 2>&1
    entry_ok "the browser module" "$temp/pin/web.json" web zigame.wasm "$work/web/zig-out/web/zigame.wasm"
    entry_ok "the engine archive" "$temp/pin/web_archive.json" web_archive libzigame-web.a "$work/web/zig-out/web/libzigame-web.a"
fi

# The runtime builds zigame without the game template. A plain build makes both at once, and zigame alone
# takes about 17 GB in ReleaseFast: the 16 GB Linux runner is shut down mid-build.
# `-j1` doesn't keep them apart: this Zig counts the steps its worker threads run and not the one
# the main thread runs, so it still runs two. The step runs here with a `zig` that notes what it
# is given.
build="$(step "Build the runtime (ReleaseFast)")"
mkdir -p "$work/build" "$work/bin"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s"\n' "$work/zig-args" > "$work/bin/zig"
chmod +x "$work/bin/zig"
(cd "$work/build" && PATH="$work/bin:$PATH" bash -c "${build//\$\{\{ matrix.flags \}\}/}") > /dev/null 2>&1
game="$(sed -n 's/^-Dgame=//p' "$work/zig-args" 2>/dev/null)"
if [ -n "$game" ] && [ -f "$work/build/$game/game.zig" ] && ! grep -q '@import' "$work/build/$game/game.zig"; then
    pass
else
    fail "the runtime is built with -Dgame naming a game that imports nothing (it got \"$game\")"
fi

# One compiler alone outgrows the Linux runner too, so it gets more swap, as much as its disk has room
# for: 12 GB at most, and 20 GB of the disk stay free. The step runs here with stand-ins that note what
# they are given.
swap="$(step "More swap for the compiler")"
for tool in free mountpoint df sudo nohup; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n' "$tool" "$work/swap-said" > "$work/bin/$tool"
done
printf 'if [ "$1" = --output=avail ] || [ "$2" = --output=avail ]; then printf "Avail\n %%s\n" "$ROOM"; fi\n' >> "$work/bin/df"
printf 'exit "$NO_SECOND_DISK"\n' >> "$work/bin/mountpoint"
printf '[ "$1" != "${REFUSED:-}" ]\n' >> "$work/bin/sudo"
chmod +x "$work"/bin/*
swaps() { # <MB free> <0: a second disk at /mnt, 1: none> <the size and the file it makes, or "none">
    : > "$work/swap-said"
    local said got
    said="$(ROOM="$1" NO_SECOND_DISK="$2" RUNNER_TEMP="$work" PATH="$work/bin:$PATH" bash -eo pipefail -c "$swap" 2>&1)"
    got="$(sed -n 's/^sudo fallocate -l //p' "$work/swap-said")"
    if [ "$3" = none ]; then
        if [ -z "$got" ] && grep -q '^::warning title=No room for more swap::' <<< "$said"; then pass; else fail "with $1 MB free there is no more swap, and a warning (it made \"$got\")"; fi
    elif [ "$got" = "$3" ] && grep -q "^sudo swapon ${3#* }\$" "$work/swap-said"; then pass
    else fail "with $1 MB free it makes and uses $3 (it made \"$got\": $said)"; fi
}
swaps 66000 0 "12G /mnt/more-swap"
swaps 28700 1 "8G /more-swap"
swaps 20600 1 none
swaps 900 1 none
# A machine that takes no more swap may still get through: a warning, and the step goes on to its second `free`.
for refused in fallocate mkswap swapon; do
    : > "$work/swap-said"
    if said="$(REFUSED="$refused" ROOM=66000 NO_SECOND_DISK=0 RUNNER_TEMP="$work" PATH="$work/bin:$PATH" bash -eo pipefail -c "$swap" 2>&1)" &&
        grep -q '^::warning title=No more swap::' <<< "$said" && [ "$(grep -c '^free ' "$work/swap-said")" = 2 ]; then pass
    else fail "when $refused fails there is a warning, and the build goes on (it said \"$said\")"; fi
done

# What was left is said on every run, and is a warning under 4 GB.
left="$(step "What the build left of the memory")"
memory() { # <MB left, or nothing> <a pattern of what it says> <0: with a warning, 1: without>
    rm -f "$work/memory-left"
    if [ -n "$1" ]; then echo "$1" > "$work/memory-left"; fi
    local said warned=1
    said="$(RUNNER_TEMP="$work" bash -eo pipefail -c "$left" 2>/dev/null)" || { fail "\"What the build left of the memory\" passes with \"$1\" left"; return; }
    if grep -q '^::warning ' <<< "$said"; then warned=0; fi
    if [ "$warned" = "$3" ] && grep -q "$2" <<< "$said"; then pass; else fail "with \"$1\" MB left it says \"$2\", warning $3 (it said \"$said\")"; fi
}
if [ -r /proc/meminfo ]; then
    memory 9000 "^At the worst moment 9000 MB of " 1
    memory 4095 "^At the worst moment 4095 MB of " 0
fi
memory "" "nothing was noted" 0
order="$(grep -oE '^      - name: (More swap for the compiler|Build the runtime \(ReleaseFast\)|What the build left of the memory)$' "$workflow" | sed 's/.*name: \(....\).*/\1/' | paste -sd' ')"
if [ "$order" = "More Buil What" ]; then pass; else fail "the swap is there before the build, and what was left is said after it (the order is \"$order\")"; fi

by_id() { # <id>: the `run:` of the step with it
    awk -v id="      - id: $1" '
        $0 == id { found = 1; next }
        found && /^        run: \|/ { body = 1; next }
        found && !body && /^      - / { exit }
        body && /[^ ]/ && !/^          / { exit }
        body { print substr($0, 11) }
    ' "$workflow"
}

# A release is for every PC of its kind. A build with no -Dtarget and no -Dcpu is for the CPU it is
# built on: a Linux runner can have AVX-512, and what it made stopped with an illegal instruction on
# a PC without it. The smoke test runs on that same runner, so only an older CPU shows it.
platforms="$(by_id platforms)"
builds() { # <with the Mac: true|false>: what the step `platforms` gives the `runtime` job, as JSON
    : > "$work/output"
    WITH_MAC="$1" GITHUB_OUTPUT="$work/output" bash -eo pipefail -c "$platforms" > "$work/said" 2>&1
    sed -n 's/^platforms=//p' "$work/output"
}
if command -v jq > /dev/null; then
    # A release has all three. A trial has the Mac's only when the repository asks for it.
    for wanted in "true windows-x86_64 linux-x86_64 macos-aarch64" "false windows-x86_64 linux-x86_64"; do
        got="$(builds "${wanted%% *}" | jq -r 'map(.target) | join(" ")')"
        if [ "$got" = "${wanted#* }" ]; then pass; else fail "with WITH_MAC=${wanted%% *} the runtimes are ${wanted#* } (they are \"$got\")"; fi
    done
    if [ "$(builds true | jq -r '.[2] | "\(.os) \(.binary) \(.asset) \"\(.flags)\""')" = 'macos-latest zigame zigame-macos-aarch64 ""' ]; then pass; else fail "the Mac's runtime has a Mac, its names and no flags (it is $(builds true | jq -c '.[2]'))"; fi
    flags="$(builds true | jq -r '.[] | "\(.target) \(.flags)"')"
else
    flags="$(sed -n "s/^ *echo '\([^ ]*\) [^ ]* [^ ]* [^ ]* \{0,1\}\([^']*\)'.*/\1 \2/p" <<< "$platforms")"
fi
# shellcheck disable=SC2016
if grep -qxF "          WITH_MAC: \${{ steps.tag.outputs.publish == 'true' || vars.MAC_CHECKS == 'on' }}" "$workflow"; then pass; else fail "a release is always built for the Mac, a trial when MAC_CHECKS is on"; fi
# Only what a trial does may ask for it: a release whose `mac` or `try-mac` was left out would end green,
# without its Mac files or with ones that nobody tried.
asks="$(awk '/^  [a-z][a-z_-]*:$/ { job = $1 } !/^ *#/ && /MAC_CHECKS/ { print job }' "$workflow" | paste -sd' ')"
if [ "$asks" = "release: rehearsal:" ]; then pass; else fail "MAC_CHECKS is asked for the list of builds and the rehearsal alone (it is in: $asks)"; fi
for target in windows-x86_64 linux-x86_64; do
    case "$(grep "^$target " <<< "$flags")" in
    *-Dcpu=baseline* | *-Dtarget=*) pass ;;
    *) fail "the $target runtime is built for the CPU of the runner that made it (its flags: $(grep "^$target " <<< "$flags"))" ;;
    esac
done
# A Mac names none (SDL's build would take it for a cross build), and build.zig refuses a release for a
# CPU newer than its platform's baseline, the M1 there.
if grep -q "released and !std.Target.Cpu.baseline(" build.zig; then pass; else fail "build.zig refuses -Drelease=true for one CPU"; fi
if [ -n "$(step "Run it on an older CPU")" ]; then pass; else fail "release.yml has a step \"Run it on an older CPU\""; fi

# A trial (the nightly run, a pull request that changes the workflow) publishes nothing. Its tag is
# `trial`, which names no release, and every step that writes to one asks `publish` first, in its
# own `if:`, its job's, or its script.
tag_step="$(by_id tag)"
first_step() { # <event> <the ref it runs from> <what is given as the tag> [<its commit>]
    : > "$work/output"
    EVENT="$1" REF="$2" TAG="$3" SHA="${4:-abc123}" GITHUB_OUTPUT="$work/output" bash -eo pipefail -c "$tag_step" > "$work/said" 2>&1
}
says() { # <event> <the ref it runs from> <output lines, space-separated>
    first_step "$1" "$2" v1.2.3
    local got
    got="$(tr '\n' ' ' < "$work/output")"
    if [ "$got" = "$3 " ]; then pass; else fail "a $1 from $2 gives \"$3\" (it gave \"$got\")"; fi
}
says push refs/tags/v1.2.3 "tag=v1.2.3 ref=abc123 publish=true from_tag=true"
says workflow_dispatch refs/tags/v1.2.3 "tag=v1.2.3 ref=abc123 publish=true from_tag=true"
# Not the tag's own run: the environment that holds the signing secrets refuses it. The tag has its full name.
says workflow_dispatch refs/heads/main "tag=v1.2.3 ref=refs/tags/v1.2.3 publish=true from_tag=false"
says workflow_dispatch refs/heads/v1.2.3 "tag=v1.2.3 ref=refs/tags/v1.2.3 publish=true from_tag=false"
says workflow_dispatch refs/tags/v1.2.2 "tag=v1.2.3 ref=refs/tags/v1.2.3 publish=true from_tag=false"
says schedule refs/heads/main "tag=trial ref=abc123 publish=false from_tag=false"
says pull_request refs/pull/7/merge "tag=trial ref=abc123 publish=false from_tag=false"

# Each line of an output file is an output of its own, and what a person gives as the tag can hold line
# breaks: started from a version tag, it could name another commit and still be let in to the secrets.
# shellcheck disable=SC2016 # as somebody would type it
for given in $'v1.2.3\nref=0123456789012345678901234567890123456789\npublish=true\nfrom_tag=true\nx<<from_tag=false' \
    $'v1.2.3\nfrom_tag=true' $'v1.2.3\n' $'main\nv1.2.3' refs/tags/v1.2.3 main "v1.2.3 " 'v1$(id)' 'v1"' v; do
    for event in workflow_dispatch push; do
        if ! first_step "$event" refs/tags/v1.2.4 "$given" && [ ! -s "$work/output" ] && grep -q '^::error::' "$work/said"; then pass; else
            fail "a $event with \"${given//$'\n'/\\n}\" as its tag is refused (it gave \"$(tr '\n' ' ' < "$work/output")\")"
        fi
    done
done

# A branch can be called like the tag, and actions/checkout takes the branch when it is given the bare name.
# Every run of the tag builds the tag's commit, whatever else has its name.
same="$work/same"
commit() { git -C "$same" -c user.name=test -c user.email=test@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
git -c init.defaultBranch=main init -q "$same" && commit "the release" && git -C "$same" tag v1.2.3 && git -C "$same" branch other-name \
    && git -C "$same" switch -q -c v1.2.3 && commit "something else" && git -C "$same" switch -q other-name
released="$(git -C "$same" rev-parse 'refs/tags/v1.2.3^{commit}')"
commit_step="$(by_id commit)"
checkout_action() { # <its `ref`>: a full name is that one, of a bare one a branch comes first, and then there are SHAs
    local at
    case "$1" in refs/*) set -- "$1" ;; *) set -- "refs/heads/$1" "refs/tags/$1" "$1" ;; esac
    for at in "$@"; do git -C "$same" checkout -q --detach "$at" 2> /dev/null && return; done
}
builds() { # <event> <the ref it runs from> <the run's own commit>: the commit that every later job checks out
    first_step "$1" "$2" v1.2.3 "$3" && checkout_action "$(sed -n 's/^ref=//p' "$work/output")" || return
    : > "$work/output"
    (cd "$same" && GITHUB_OUTPUT="$work/output" bash -eo pipefail -c "${commit_step:-exit 9}") > /dev/null 2>&1
    sed -n 's/^ref=//p' "$work/output"
}
for from in "push refs/tags/v1.2.3 $released" "workflow_dispatch refs/tags/v1.2.3 $released" \
    "workflow_dispatch refs/heads/v1.2.3 $(git -C "$same" rev-parse refs/heads/v1.2.3)" "workflow_dispatch refs/heads/main $(git -C "$same" rev-parse main)"; do
    read -r event ref own <<< "$from"
    got="$(builds "$event" "$ref" "$own")"
    if [ -n "$released" ] && [ "$got" = "$released" ]; then pass; else fail "a $event from $ref builds the tag's commit $released, beside a branch of that name (it built \"$got\")"; fi
done

unguarded="$(awk '
    function done_step() { if (writes && !(guarded || job_guarded)) print name }
    /^  [a-z_-]+:$/ { done_step(); writes = guarded = job_guarded = 0; name = $1; injob = 1 }
    /^    if: .*publish == .true./ { job_guarded = 1 }
    /^      - / { done_step(); writes = guarded = 0; name = $0 }
    /^        if: .*publish == .true./ { guarded = 1 }
    /^          \[ "\$PUBLISH" = true \] \|\| exit 0$/ { guarded = 1 }
    # This script asks for itself, and attaches nothing without a yes (tools/ci/release_windows_test.sh).
    /^          PUBLISH: / { asked = 1 }
    /^      - / { asked = 0 }
    /release_windows\.sh attach/ && asked { guarded = 1 }
    /gh release (upload|create|edit|delete)|release_(mac|windows)\.sh( attach)?|release_list\.sh attach|channel_pre\.sh/ && !/^ *#/ && !/^    paths: / && !/release_windows\.sh (programs|ready|installer)/ { writes = 1; steps++ }
    END { done_step(); if (steps < 9) print "only " steps " steps that write to a release were found" }
' "$workflow")"
if [ -z "$unguarded" ]; then pass; else fail "a trial could publish: $unguarded"; fi

# No release is made before the whole GPU tier passed on its commit: the gate is the step before the
# one that makes the release, and a trial, which publishes nothing, does not wait for it.
order="$(awk '/release_gate\.sh/ && !/^ *#/ { print "gate" } /gh release create/ && !/^ *#/ { print "create" }' "$workflow" | paste -sd' ')"
if [ "$order" = "gate create" ]; then pass; else fail "tools/ci/release_gate.sh runs before the release is made (the order is \"$order\")"; fi

# appimagetool stops without desktop-file-validate, and a runner image can come without it: the step
# that makes the AppImage installs it first when it is not there.
order="$(awk '/install .*desktop-file-utils/ { print "validate" } /appimagetool" "\$DL/ { print "appimage" }' "$workflow" | paste -sd" ")"
if [ "$order" = "validate appimage" ]; then pass; else fail "desktop-file-validate is there before the AppImage is made (the order is \"$order\")"; fi

echo "tools/ci/release_runtime_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
