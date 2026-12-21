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

# The Linux runtime builds one compile at a time. zigame and the game template in ReleaseFast peak
# at about 11 GB and 10 GB; at once they outgrow the 16 GB Linux runner, which stopped answering
# an hour into the 1.1.0-rc.1 build. (Windows and macOS grow their page files and finish.)
linux_flags="$(awk '/- target: linux-x86_64/ { found = 1 } found && /flags:/ { print; exit }' "$workflow")"
if printf '%s\n' "$linux_flags" | grep -q -- '-j1'; then
    pass
else
    fail "the linux-x86_64 runtime builds with -j1 (its line: $(printf "%s" "$linux_flags" | sed "s/^ *//"))"
fi

echo "tools/ci/release_runtime_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
