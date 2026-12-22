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

# The runtime builds zigame without the game template. A plain build makes both, about 11 GB and
# 10 GB in ReleaseFast; at once they outgrow the 16 GB Linux runner, which is shut down mid-build.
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

# A release is for every PC of its kind. A build with no -Dtarget and no -Dcpu is for the CPU it is
# built on: a Linux runner can have AVX-512, and what it made stopped with an illegal instruction on
# a PC without it. The smoke test runs on that same runner, so only an older CPU shows it.
flags="$(awk '/^          - target: / { target = $3 } /^            flags: / && target { sub(/^            flags: /, ""); print target, $0; target = "" }' "$workflow")"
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
tag_step="$(awk '/- id: tag/ { found = 1 } found && /run: \|/ { body = 1; next } body && !/^          / { exit } body { print substr($0, 11) }' "$workflow")"
says() { # <event> <the ref it runs from> <output lines, space-separated>
    local got
    got="$(EVENT="$1" REF="$2" TAG=v1.2.3 SHA=abc123 GITHUB_OUTPUT="$work/output" bash -c "$tag_step" 2>&1 | tr '\n' ' ')"
    if [ "$got" = "$3 " ]; then pass; else fail "a $1 from $2 gives \"$3\" (it gave \"$got\")"; fi
}
says push refs/tags/v1.2.3 "tag=v1.2.3 ref=v1.2.3 publish=true from_tag=true"
says workflow_dispatch refs/tags/v1.2.3 "tag=v1.2.3 ref=v1.2.3 publish=true from_tag=true"
# Not the tag's own run: the environment that holds the signing secrets refuses it.
says workflow_dispatch refs/heads/main "tag=v1.2.3 ref=v1.2.3 publish=true from_tag=false"
says workflow_dispatch refs/heads/v1.2.3 "tag=v1.2.3 ref=v1.2.3 publish=true from_tag=false"
says workflow_dispatch refs/tags/v1.2.2 "tag=v1.2.3 ref=v1.2.3 publish=true from_tag=false"
says schedule refs/heads/main "tag=trial ref=abc123 publish=false from_tag=false"
says pull_request refs/pull/7/merge "tag=trial ref=abc123 publish=false from_tag=false"
unguarded="$(awk '
    function done_step() { if (writes && !(guarded || job_guarded)) print name }
    /^  [a-z_-]+:$/ { done_step(); writes = guarded = job_guarded = 0; name = $1; injob = 1 }
    /^    if: .*publish == .true./ { job_guarded = 1 }
    /^      - / { done_step(); writes = guarded = 0; name = $0 }
    /^        if: .*publish == .true./ { guarded = 1 }
    /^          \[ "\$PUBLISH" = true \] \|\| exit 0$/ { guarded = 1 }
    /gh release (upload|create|edit|delete)|release_mac\.sh|release_list\.sh attach|channel_pre\.sh/ && !/^ *#/ { writes = 1; steps++ }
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
