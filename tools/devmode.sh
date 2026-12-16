#!/usr/bin/env bash
# Switch the dependency chain between "pinned" (git+https URL + hash, what CI and a fresh
# clone use) and "dev" (sibling checkouts by relative path, for hacking on the design
# system and the dvui fork alongside the engine).
#
#   tools/devmode.sh on     # zigame -> ../dvui-ds, dvui-ds -> ../dvui   (uncommitted!)
#   tools/devmode.sh off    # re-pin both to the CURRENT HEAD of each sibling (must be pushed)
#   tools/devmode.sh status
#
# Never commit a build.zig.zon that points at "../": CI has no siblings. `off` refuses to
# pin a commit that is not on the remote.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ds_dir="$root/../dvui-ds"
dvui_dir="$root/../dvui"
zig="$root/tools/zig"

zon_zigame="$root/build.zig.zon"
zon_ds="$ds_dir/build.zig.zon"

pin() { # file, dep-name, url-repo, sha, hash
  python - "$1" "$2" "$3" "$4" "$5" <<'EOF'
import re, sys
path, dep, repo, sha, h = sys.argv[1:]
s = open(path, encoding='utf-8').read()
block = re.compile(r'(\.' + re.escape(dep) + r' = \.\{)(.*?)(\n\s*\},)', re.S)
m = block.search(s)
if not m: sys.exit(f"dependency .{dep} not found in {path}")
body = m.group(2)
lazy = '\n            .lazy = true,' if '.lazy = true' in body else ''
new = m.group(1) + f'\n            .url = "git+https://github.com/Lightning-Studio-Soft/{repo}.git#{sha}",\n            .hash = "{h}",' + lazy + m.group(3)
open(path, 'w', encoding='utf-8', newline='\n').write(s[:m.start()] + new + s[m.end():])
print(f"{path}: .{dep} -> {repo}@{sha[:7]}")
EOF
}

unpin() { # file, dep-name, relative path
  python - "$1" "$2" "$3" <<'EOF'
import re, sys
path, dep, rel = sys.argv[1:]
s = open(path, encoding='utf-8').read()
block = re.compile(r'(\.' + re.escape(dep) + r' = \.\{)(.*?)(\n\s*\},)', re.S)
m = block.search(s)
if not m: sys.exit(f"dependency .{dep} not found in {path}")
lazy = '\n            .lazy = true,' if '.lazy = true' in m.group(2) else ''
new = m.group(1) + f'\n            .path = "{rel}",' + lazy + m.group(3)
open(path, 'w', encoding='utf-8', newline='\n').write(s[:m.start()] + new + s[m.end():])
print(f"{path}: .{dep} -> path {rel}")
EOF
}

case "${1:-status}" in
  on)
    [[ -d "$ds_dir" && -d "$dvui_dir" ]] || { echo "need sibling checkouts ../dvui-ds and ../dvui" >&2; exit 1; }
    unpin "$zon_zigame" dvui_ds "../dvui-ds"
    unpin "$zon_ds" dvui "../dvui"
    # Zig master's cached configuration does not notice a changed .path dependency;
    # drop the caches so the next build really configures against the siblings.
    rm -rf "$root/.zig-cache" "$ds_dir/.zig-cache"
    echo "dev mode ON — do not commit these build.zig.zon changes"
    ;;
  off)
    for d in "$dvui_dir" "$ds_dir"; do
      sha="$(git -C "$d" rev-parse HEAD)"
      if ! git -C "$d" branch -r --contains "$sha" >/dev/null 2>&1 || [[ -z "$(git -C "$d" branch -r --contains "$sha")" ]]; then
        echo "$d HEAD $sha is not pushed; push first" >&2; exit 1
      fi
    done
    dvui_sha="$(git -C "$dvui_dir" rev-parse HEAD)"
    dvui_hash="$("$zig" fetch "git+https://github.com/Lightning-Studio-Soft/dvui.git#$dvui_sha" 2>&1 | tail -1)"
    pin "$zon_ds" dvui dvui "$dvui_sha" "$dvui_hash"
    ds_sha="$(git -C "$ds_dir" rev-parse HEAD)"
    if [[ -n "$(git -C "$ds_dir" status --porcelain build.zig.zon)" ]]; then
      echo "dvui-ds build.zig.zon changed by re-pin; commit and push it, then run 'off' again for zigame" >&2
      exit 2
    fi
    ds_hash="$("$zig" fetch "git+https://github.com/Lightning-Studio-Soft/dvui-ds.git#$ds_sha" 2>&1 | tail -1)"
    pin "$zon_zigame" dvui_ds dvui-ds "$ds_sha" "$ds_hash"
    rm -rf "$root/.zig-cache" "$ds_dir/.zig-cache"
    echo "dev mode OFF — pinned; verify with: tools/zig build test"
    ;;
  status)
    grep -nE '\.(path|url) = ' "$zon_zigame" "$zon_ds" 2>/dev/null | grep -E 'dvui' || true
    ;;
  *) echo "usage: tools/devmode.sh on|off|status" >&2; exit 1 ;;
esac
