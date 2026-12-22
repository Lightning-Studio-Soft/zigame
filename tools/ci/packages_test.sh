        # Like the build runner Windows starts for a long report: a pipe breaks it partway.
        if [ -n "${FAKE_PIPE_BREAKS:-}" ] && [ -p /dev/stdout ]; then
            echo "file: 0: partway"
            echo "error: the following build command exited with code 3" >&2
            exit 3
        fi
#!/usr/bin/env bash
# Tests for tools/ci/packages.sh: when CI's cache misses, the pinned packages come from one release
# asset, and only packages whose hash Zig's own computation confirms go into zig-pkg/.
#
#   bash tools/ci/packages_test.sh
#
# A fake repository with two tiny packages (the root names `a`, and `a` names `b`, lazily) and a
# lazy `c` that no build asked for, so no zig-pkg/ holds it (as dvui names backends zigame never
# builds); a fake `zig` that hashes a package from its files the way `zig fetch --debug-hash`
# reports it; and a folder that stands for the release.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

passed=0
failed=0
pass() { passed=$((passed + 1)); }
fail() {
    echo "FAIL $1"
    [ -f "$scratch/out" ] && sed 's/^/  | /' "$scratch/out" | tail -8
    failed=$((failed + 1))
}

# The fake zig. `env` names its global cache; `fetch --debug-hash <dir>` prints a line for every file
# it hashes (all but *.skip, which stand for the files a manifest's `paths` leave out), then the
# package's hash, and leaves the package's tarball in the global cache, as the real one does.
mkdir -p "$scratch/bin" "$scratch/gc/p"
cat > "$scratch/bin/zig" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    env) printf '.{\n    .global_cache_dir = "%s",\n}\n' "$FAKE_GC" ;;
    fetch)
        [ "$2" = --debug-hash ] && [ -d "$3" ] || { echo "fake zig: fetch --debug-hash <dir>" >&2; exit 2; }
        # Like the build runner Windows starts for a long report: a pipe breaks it partway.
        if [ -n "${FAKE_PIPE_BREAKS:-}" ] && [ -p /dev/stdout ]; then
            echo "file: 0: partway"
            echo "error: the following build command exited with code 3" >&2
            exit 3
        fi
        lines="$(cd "$3" && find . \( -type f -o -type l \) ! -name '*.skip' | sed 's|^\./||' | LC_ALL=C sort |
            while IFS= read -r f; do printf 'file: %s: %s\n' "$(sha256sum < "$f" | cut -c1-64)" "$f"; done)"
        hash="fake-$(printf '%s\n' "$lines" | sha256sum | cut -c1-24)"
        printf '%s\n%s\n' "$lines" "$hash"
        [ -n "${FAKE_WARN:-}" ] && echo "warning: $FAKE_WARN" >&2
        : > "$FAKE_GC/p/$hash.tar.gz"
        ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$scratch/bin/zig"
export ZIG="$scratch/bin/zig" FAKE_GC="$scratch/gc"

# A package from the folder $1, moved into the store $2 under its hash; prints the hash.
store="$scratch/full"
mkdir -p "$store"
package() {
    local hash
    hash="$("$ZIG" fetch --debug-hash "$1" | tail -1)"
    mv "$1" "$store/$hash"
    echo "$hash"
}
mkdir -p "$scratch/b"
echo "b's code" > "$scratch/b/b.c"
echo "MIT" > "$scratch/b/LICENSE"
b="$(package "$scratch/b")"
mkdir -p "$scratch/a"
echo "a's code" > "$scratch/a/a.zig"
echo "Zlib" > "$scratch/a/LICENSE.txt"
cat > "$scratch/a/build.zig.zon" <<EOF
.{
    .name = .a,
    .dependencies = .{
        .b = .{ .url = "https://example.invalid/b.tar.gz", .hash = "$b", .lazy = true },
    },
}
EOF
a="$(package "$scratch/a")"
c="c-0.1.0-NoBuildAskedForIt"

# The fake repository: this script, a manifest that names `a` and the lazy `c`, and a path
# dependency that names `a` again. The commented-out dependency is not one.
repo="$scratch/repo"
mkdir -p "$repo/tools/ci" "$repo/vendor/v" "$repo/zig-pkg"
cp tools/ci/packages.sh "$repo/tools/ci/"
cat > "$repo/build.zig.zon" <<EOF
.{
    .name = .game,
    .dependencies = .{
        .v = .{ .path = "vendor/v" },
        .a = .{
            .url = "git+https://example.invalid/a.git#0123",
            .hash = "$a",
        },
        .c = .{ .url = "https://example.invalid/c.tar.gz", .hash = "$c", .lazy = true },
        // .old = .{ .url = "https://example.invalid/old.tar.gz", .hash = "old-0.1.0-AAAA" },
    },
    .paths = .{ "build.zig", "build.zig.zon" },
}
EOF
printf '.{ .name = .v, .dependencies = .{ .a = .{ .url = "x", .hash = "%s" } } }\n' "$a" > "$repo/vendor/v/build.zig.zon"
printf 'The licences of the packages below.\n' > "$repo/THIRD_PARTY_NOTICES.md"
script="$repo/tools/ci/packages.sh"

# The release: a folder of assets, empty until a test puts one there.
release="$scratch/release"
mkdir -p "$release"
export ZIGAME_CI_PACKAGES_FROM="$release"

# restore <want exit code>: runs restore in the fake repository, its output in $scratch/out.
restore() {
    bash "$script" restore > "$scratch/out" 2>&1
    local code=$?
    [ "$code" = "$1" ] || { echo "restore exited $code, want $1" >> "$scratch/out"; return 1; }
}
reset() { rm -rf "$repo/zig-pkg" "$scratch/gc/p"/* "$release"/*; mkdir -p "$repo/zig-pkg"; }
left_over() { ls -A "$repo/zig-pkg" | grep -v '^fake-' || ls -A "$scratch/gc/p" | grep .; }

# list: every package the manifests reach, through the packages too, sorted; a lazy one when the
# zig-pkg/ holds it, and the lazy ones it lacks named on stderr.
if bash "$script" list "$store" > "$scratch/out" 2> "$scratch/err" &&
    [ "$(cat "$scratch/out")" = "$(printf '%s\n' "$a" "$b" | LC_ALL=C sort)" ] && grep -q "^  $c$" "$scratch/err"; then
    pass
else
    fail "list prints every package reachable, once, sorted, and names the lazy ones not here"
fi

# name: from the repository's own manifests alone, so CI knows it before any package is here.
name="$(bash "$script" name 2> "$scratch/out")"
if [[ "$name" =~ ^zig-pkg-[0-9a-f]{16}\.tar\.gz$ ]]; then pass; else fail "name is zig-pkg-<digest>.tar.gz (got '$name')"; fi
cp -r "$store"/. "$repo/zig-pkg/"
if [ "$(bash "$script" name)" = "$name" ]; then pass; else fail "the name does not depend on what zig-pkg holds"; fi
reset
cp "$repo/build.zig.zon" "$scratch/zon"
sed -i.bak "s/\"$a\"/\"${a}0\"/" "$repo/build.zig.zon"
if [ "$(bash "$script" name)" != "$name" ]; then pass; else fail "the name changes when a package's hash changes"; fi
cp "$scratch/zon" "$repo/build.zig.zon"
if [ "$(bash "$script" name)" = "$name" ]; then pass; else fail "the same manifests give the same name"; fi

# pack: exactly the listed packages, licences included, and the repository's THIRD_PARTY_NOTICES.md
# beside them; it fails, writing nothing, on a missing package or without the notices.
mkdir -p "$scratch/extra-store"
cp -r "$store"/. "$scratch/extra-store/"
mkdir -p "$scratch/extra-store/unused-0.0.0-ZZZZ"
# The names are read whole first: tar fails when a reader (`grep -q`) stops at its match.
if bash "$script" pack "$scratch/extra-store" "$scratch/asset.tar.gz" > "$scratch/out" 2>&1 &&
    packed="$(tar -tzf "$scratch/asset.tar.gz")" &&
    [ "$(cut -d/ -f1 <<< "$packed" | LC_ALL=C sort -u | tr '\n' ' ')" = "$(printf '%s ' "$a" "$b" THIRD_PARTY_NOTICES.md | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')" ] &&
    grep -qx "$b/LICENSE" <<< "$packed" && grep -qx "$a/LICENSE.txt" <<< "$packed"; then
    pass
else
    fail "pack writes exactly the listed packages, with their licences"
fi
case "$(tar --version 2> /dev/null)" in
*GNU*)
    if [ -z "$(tar -tvzf "$scratch/asset.tar.gz" | awk '$2 != "0/0"')" ]; then pass; else fail "pack names no user or group of this machine"; fi
    ;;
esac
if [ "$(tar -xzOf "$scratch/asset.tar.gz" THIRD_PARTY_NOTICES.md 2> /dev/null)" = "$(cat "$repo/THIRD_PARTY_NOTICES.md")" ]; then
    pass
else
    fail "pack puts the repository's THIRD_PARTY_NOTICES.md at the top of the asset"
fi
mv "$repo/THIRD_PARTY_NOTICES.md" "$scratch/notices"
if ! bash "$script" pack "$scratch/extra-store" "$scratch/bare.tar.gz" > "$scratch/out" 2>&1 &&
    grep -q THIRD_PARTY_NOTICES.md "$scratch/out" && [ ! -e "$scratch/bare.tar.gz" ]; then
    pass
else
    fail "pack fails without THIRD_PARTY_NOTICES.md and writes nothing"
fi
mv "$scratch/notices" "$repo/THIRD_PARTY_NOTICES.md"
mkdir -p "$scratch/partial"
cp -r "$store/$b" "$scratch/partial/"
if ! bash "$script" pack "$scratch/partial" "$scratch/partial.tar.gz" > "$scratch/out" 2>&1 &&
    grep -q "^  $a\$" "$scratch/out" && [ ! -e "$scratch/partial.tar.gz" ]; then
    pass
else
    fail "pack fails on a missing package, names it and writes nothing"
fi
# A lazy one no build there asked for is left out, and named.
rm -rf "$scratch/partial" && mkdir -p "$scratch/partial"
cp -r "$store/$a" "$scratch/partial/"
if bash "$script" pack "$scratch/partial" "$scratch/partial.tar.gz" > "$scratch/out" 2>&1 &&
    grep -q "^  $b\$" "$scratch/out" &&
    [ "$(tar -tzf "$scratch/partial.tar.gz" | cut -d/ -f1 | grep -vx THIRD_PARTY_NOTICES.md | LC_ALL=C sort -u)" = "$a" ]; then
    pass
else
    fail "pack leaves out a lazy package the zig-pkg lacks, and names it"
fi

# restore: the missing packages come in, verified; nothing is left behind.
reset
cp "$scratch/asset.tar.gz" "$release/$name"
if restore 0 && diff -r "$store" "$repo/zig-pkg" > /dev/null && [ -z "$(left_over)" ]; then
    pass
else
    fail "missing packages are restored, and nothing else is left in zig-pkg or Zig's cache"
fi

# Only the folders named by a missing hash come in: the notices, and anything else in the asset, stay out.
reset
rm -rf "$scratch/t" && mkdir -p "$scratch/t/stray-folder"
tar -xzf "$scratch/asset.tar.gz" -C "$scratch/t"
echo stray > "$scratch/t/stray-folder/file" && echo stray > "$scratch/t/README.txt"
tar -czf "$release/$name" -C "$scratch/t" .
if restore 0 && diff -r "$store" "$repo/zig-pkg" > /dev/null && [ -z "$(left_over)" ]; then
    pass
else
    fail "restore takes only folders named by a missing hash, not the notices or other entries"
fi

# Only the missing ones move: a package already here is left as it is.
reset
cp "$scratch/asset.tar.gz" "$release/$name"
cp -r "$store/$a" "$repo/zig-pkg/"
echo here > "$repo/zig-pkg/$a/mark.skip"
if restore 0 && [ -f "$repo/zig-pkg/$a/mark.skip" ] && diff -r "$store/$b" "$repo/zig-pkg/$b" > /dev/null; then
    pass
else
    fail "only the missing packages move"
fi

# A warning Zig prints on stderr after the hash is not taken for the hash.
reset
cp "$scratch/asset.tar.gz" "$release/$name"
if FAKE_WARN="a newer zig exists" restore 0 && diff -r "$store" "$repo/zig-pkg" > /dev/null; then
    pass
else
    fail "a warning on stderr is not taken for the hash"
fi

# A zig whose report breaks in a pipe, as the build runner on Windows does with a long one.
reset
cp "$scratch/asset.tar.gz" "$release/$name"
if FAKE_PIPE_BREAKS=1 restore 0 && diff -r "$store" "$repo/zig-pkg" > /dev/null; then
    pass
else
    fail "zig's report is read from a file, not through a pipe"
fi

# Nothing missing: no asset is read.
reset
cp -r "$store"/. "$repo/zig-pkg/"
mkdir "$repo/zig-pkg/$c"
if restore 0 && grep -q "every package is here" "$scratch/out"; then pass; else fail "with nothing missing, nothing is read"; fi

# No asset for this digest: said, and CI fetches from the network as before.
reset
if restore 0 && grep -q "no $name" "$scratch/out" && [ -z "$(ls -A "$repo/zig-pkg")" ]; then
    pass
else
    fail "no matching asset is a quiet fallback"
fi

# A download that is not an archive: the same fallback.
reset
echo "<html>rate limited</html>" > "$release/$name"
if restore 0 && [ -z "$(ls -A "$repo/zig-pkg")" ]; then pass; else fail "an asset that is not an archive falls back"; fi

# A tampered package is refused: its content no longer gives the hash it is named by.
tampered() { # <how>: an asset made from the store, changed by the function named
    rm -rf "$scratch/t" && mkdir -p "$scratch/t" && cp -r "$store"/. "$scratch/t/"
    "$1"
    tar -czf "$release/$name" -C "$scratch/t" "$a" "$b"
}
change_b() { echo "evil" >> "$scratch/t/$b/b.c"; }
reset
tampered change_b
if restore 1 && grep -q "^::error::.*$b" "$scratch/out" && [ ! -e "$repo/zig-pkg/$b" ] &&
    diff -r "$store/$a" "$repo/zig-pkg/$a" > /dev/null; then
    pass
else
    fail "a tampered package is refused, and the good one still comes in"
fi

# So is one with a file its hash leaves out: Zig would have deleted it, so it was added later.
extra_a() { echo "evil" > "$scratch/t/$a/build.skip"; }
reset
tampered extra_a
if restore 1 && grep -q "^::error::.*$a" "$scratch/out" && [ ! -e "$repo/zig-pkg/$a" ]; then
    pass
else
    fail "a package with a file outside its hash is refused"
fi

# And a package that is a link to somewhere else.
link_b() { rm -rf "${scratch:?}/t/$b" && ln -s /tmp "$scratch/t/$b"; }
reset
tampered link_b
if restore 1 && [ ! -e "$repo/zig-pkg/$b" ]; then pass; else fail "a package that is a link is refused"; fi

bash "$script" > /dev/null 2>&1
if [ $? = 2 ]; then pass; else fail "no command is a usage error"; fi

echo "tools/ci/packages_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
